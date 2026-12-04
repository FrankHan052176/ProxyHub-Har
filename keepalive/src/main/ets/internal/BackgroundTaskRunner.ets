import common from '@ohos.app.ability.common';
import wantAgent from '@ohos.app.ability.wantAgent';
import { BusinessError } from '@ohos.base';
import hilog from '@ohos.hilog';
import notificationManager from '@ohos.notificationManager';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyHubBgTask';
const START_RETRY_DELAYS_MS: number[] = [350, 900];
const DEFAULT_REFRESH_MS: number = 120000;
const MIN_REFRESH_MS: number = 15000;
const MAX_REFRESH_MS: number = 300000;
const TEMPLATE_NAME: string = 'downloadTemplate';
const LIVE_VIEW_TYPE_CODE: number = 8;

interface ByteSample {
  ts: number;
  bytes: number;
}

export interface BackgroundTaskConfig {
  title: string;
  subtitle: string;
  refreshIntervalMs?: number;
  observeSuspend?: boolean;
  onEvent?: (type: string, message: string, code: number, intentionalStop: boolean) => void;
  onStateChange?: () => void;
}

export interface BackgroundTaskSnapshot {
  taskState: string;
  notificationPublishCount: number;
  notificationFailCount: number;
  lastNotificationTs: number;
}

/**
 * Internal optional DATA_TRANSFER background task + status notification runner.
 * Only instantiated when the host app explicitly enables `keepAlive`.
 */
export class BackgroundTaskRunner {
  private readonly context: common.UIAbilityContext;
  private readonly bundleName: string;
  private readonly abilityName: string;
  private readonly title: string;
  private readonly subtitle: string;
  private readonly refreshIntervalMs: number;
  private readonly observeSuspend: boolean;
  private readonly onEvent?: (type: string, message: string, code: number, intentionalStop: boolean) => void;
  private readonly onStateChange?: () => void;

  private operationTail: Promise<void> = Promise.resolve();
  private running: boolean = false;
  private taskOwned: boolean = false;
  private taskStarting: boolean = false;
  private taskWasCancelled: boolean = false;
  private stopping: boolean = false;
  private connected: boolean = false;
  private backgroundMode: boolean = false;

  private taskId: number = -1;
  private notificationId: number = -1;
  private taskState: string = 'idle';
  private startedAtTs: number = 0;

  private cancelListening: boolean = false;
  private activeListening: boolean = false;
  private suspendListening: boolean = false;

  private notifyTimer: number = -1;
  private publishCount: number = 0;
  private failCount: number = 0;
  private lastPublishTs: number = 0;
  private pendingPublish: Promise<void> | undefined = undefined;
  private samples: ByteSample[] = [];

  private readonly onTaskCancel = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (!this.ownsTaskEvent(info.id)) {
      return;
    }
    this.taskWasCancelled = true;
    this.taskOwned = false;
    this.taskId = -1;
    this.running = false;
    this.taskState = `cancelled(${info.reason})`;
    this.stopNotificationTimer();
    this.emit('continuous_task_cancel', `后台任务被系统取消 reason=${info.reason}`, info.reason, this.stopping);
  };

  private readonly onTaskSuspend = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (!this.ownsTaskEvent(info.continuousTaskId)) {
      return;
    }
    this.taskState = info.suspendState ? `suspended(${info.suspendReason})` : 'active';
    this.emit('continuous_task_suspend', `后台任务暂停状态变更 suspend=${info.suspendState}`, info.suspendReason, false);
  };

  private readonly onTaskActive = (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (!this.ownsTaskEvent(info.id)) {
      return;
    }
    this.taskState = 'active';
    this.emit('continuous_task_active', `后台任务已激活 taskId=${info.id}`, 0, false);
  };

  constructor(context: common.UIAbilityContext, config: BackgroundTaskConfig) {
    this.context = context;
    this.bundleName = context.abilityInfo.bundleName;
    this.abilityName = context.abilityInfo.name;
    this.title = config.title.trim().length > 0 ? config.title.trim() : `${this.bundleName} 运行中`;
    this.subtitle = config.subtitle.trim().length > 0 ? config.subtitle.trim() : '已接入 ProxyHub';
    const rawRefresh: number = config.refreshIntervalMs !== undefined ? Math.floor(config.refreshIntervalMs) : DEFAULT_REFRESH_MS;
    this.refreshIntervalMs = Math.min(MAX_REFRESH_MS, Math.max(MIN_REFRESH_MS, rawRefresh));
    this.observeSuspend = config.observeSuspend === true;
    this.onEvent = config.onEvent;
    this.onStateChange = config.onStateChange;
  }

  getSnapshot(): BackgroundTaskSnapshot {
    return {
      taskState: this.taskState,
      notificationPublishCount: this.publishCount,
      notificationFailCount: this.failCount,
      lastNotificationTs: this.lastPublishTs
    };
  }

  getRefreshIntervalMs(): number {
    return this.refreshIntervalMs;
  }

  setConnected(connected: boolean): void {
    this.connected = connected;
    if (!this.backgroundMode) {
      this.notifyState();
    }
  }

  setBackgroundMode(background: boolean): void {
    this.backgroundMode = background;
  }

  reportBytes(bytes: number): void {
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return;
    }
    const now: number = Date.now();
    const whole: number = Math.floor(bytes);
    const len: number = this.samples.length;
    if (len > 0 && now - this.samples[len - 1].ts < 1000) {
      this.samples[len - 1].bytes += whole;
    } else {
      this.samples.push({ ts: now, bytes: whole });
    }
    this.pruneSamples(now);
  }

  ensureTask(): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      if (this.taskOwned && this.taskState === 'active' && this.running) {
        return;
      }
      this.stopping = false;
      this.taskWasCancelled = false;
      if (this.startedAtTs === 0) {
        this.startedAtTs = Date.now();
      }
      this.taskState = 'starting';
      try {
        await this.startContinuousTask();
        this.running = true;
        this.startNotificationLoop();
        await this.publishNotificationNow();
        this.notifyState();
      } catch (error) {
        const err: BusinessError = error as BusinessError;
        const code: number = typeof err.code === 'number' ? err.code : -1;
        this.taskState = `failed(${code})`;
        this.running = false;
        this.emit('continuous_task_failed', `后台任务启动失败: ${code} ${err.message || String(error)}`, code, false);
        throw error as Error;
      }
    });
  }

  refreshNotificationNow(): Promise<void> {
    return this.publishNotificationNow();
  }

  stop(): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      this.stopping = true;
      this.running = false;
      this.stopNotificationTimer();
      this.samples = [];
      try {
        await this.stopContinuousTask();
      } catch (error) {
        const err: BusinessError = error as BusinessError;
        const code: number = typeof err.code === 'number' ? err.code : -1;
        this.emit('stop_task_failed', `停止后台任务失败: ${code} ${err.message || String(error)}`, code, true);
      }
      this.removeTaskListeners();
      this.stopping = false;
      this.notifyState();
    });
  }

  private async startContinuousTask(): Promise<void> {
    this.taskId = -1;
    this.notificationId = -1;
    this.taskWasCancelled = false;
    this.taskStarting = true;
    try {
      this.ensureTaskListeners();
      const agentInfo: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: this.bundleName, abilityName: this.abilityName }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(agentInfo);
      const maxAttempts: number = START_RETRY_DELAYS_MS.length + 1;
      let lastError: Error | undefined = undefined;

      for (let attempt: number = 0; attempt < maxAttempts; attempt++) {
        this.taskWasCancelled = false;
        try {
          const task: backgroundTaskManager.ContinuousTaskNotification =
            await backgroundTaskManager.startBackgroundRunning(this.context, ['dataTransfer'], agent);
          this.taskId = task.continuousTaskId === undefined ? -1 : task.continuousTaskId;
          this.notificationId = task.notificationId;
          if (this.taskWasCancelled) {
            throw new Error('后台任务在申请期间已被取消');
          }
          this.taskOwned = true;
          this.taskState = 'active';
          this.emit('continuous_task_started', `后台任务已启动 taskId=${this.taskId}`, 0, false);
          return;
        } catch (error) {
          lastError = error as Error;
          const err: BusinessError = error as BusinessError;
          hilog.warn(
            LOG_DOMAIN,
            LOG_TAG,
            'startBackgroundRunning attempt=%{public}d/%{public}d failed code=%{public}d msg=%{public}s',
            attempt + 1,
            maxAttempts,
            typeof err.code === 'number' ? err.code : -1,
            err.message || String(error)
          );
          if (attempt + 1 < maxAttempts) {
            await this.clearStaleTasks();
            const delayMs: number = START_RETRY_DELAYS_MS[attempt];
            await new Promise<void>((resolve): void => {
              setTimeout((): void => resolve(), delayMs);
            });
          }
        }
      }
      throw lastError !== undefined ? lastError : new Error('后台任务启动失败');
    } finally {
      this.taskStarting = false;
    }
  }

  private async clearStaleTasks(): Promise<void> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(this.context, true);
      for (let i: number = 0; i < tasks.length; i++) {
        if (tasks[i].backgroundModes.indexOf('dataTransfer') >= 0 && tasks[i].abilityName === this.abilityName) {
          try {
            await backgroundTaskManager.stopBackgroundRunning(this.context);
          } catch (_ignored) {
          }
          return;
        }
      }
    } catch (_ignored) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.context);
      } catch (_ignored2) {
      }
    }
  }

  private async stopContinuousTask(): Promise<void> {
    if (!this.taskOwned) {
      return;
    }
    if (this.taskId >= 0) {
      await backgroundTaskManager.stopBackgroundRunning(this.context, this.taskId);
    } else {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
    }
    this.taskOwned = false;
    this.taskState = 'stopped';
  }

  private ensureTaskListeners(): void {
    if (!this.cancelListening) {
      backgroundTaskManager.on('continuousTaskCancel', this.onTaskCancel);
      this.cancelListening = true;
    }
    if (!this.activeListening) {
      backgroundTaskManager.on('continuousTaskActive', this.onTaskActive);
      this.activeListening = true;
    }
    if (this.observeSuspend && !this.suspendListening) {
      backgroundTaskManager.on('continuousTaskSuspend', this.onTaskSuspend);
      this.suspendListening = true;
    }
  }

  private removeTaskListeners(): void {
    if (this.suspendListening) {
      try {
        backgroundTaskManager.off('continuousTaskSuspend', this.onTaskSuspend);
      } catch (_ignored) {
      }
      this.suspendListening = false;
    }
    if (this.activeListening) {
      try {
        backgroundTaskManager.off('continuousTaskActive', this.onTaskActive);
      } catch (_ignored) {
      }
      this.activeListening = false;
    }
    if (this.cancelListening) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', this.onTaskCancel);
      } catch (_ignored) {
      }
      this.cancelListening = false;
    }
  }

  private startNotificationLoop(): void {
    this.stopNotificationTimer();
    this.notifyTimer = setInterval((): void => {
      this.publishNotificationNow().catch((): void => {});
    }, this.refreshIntervalMs);
  }

  private stopNotificationTimer(): void {
    if (this.notifyTimer !== -1) {
      clearInterval(this.notifyTimer);
      this.notifyTimer = -1;
    }
  }

  private publishNotificationNow(): Promise<void> {
    if (this.notificationId < 0) {
      return Promise.resolve();
    }
    if (this.pendingPublish !== undefined) {
      return this.pendingPublish;
    }
    const op: Promise<void> = this.doPublishNotification();
    this.pendingPublish = op;
    op.then((): void => {
      this.pendingPublish = undefined;
    }, (): void => {
      this.pendingPublish = undefined;
    });
    return op;
  }

  private async doPublishNotification(): Promise<void> {
    if (this.notificationId < 0) {
      return;
    }
    const now: number = Date.now();
    const nextProgress: number = (this.publishCount % 99) + 1;
    const statusText: string = this.formatStatusText(now);
    const data: Record<string, Object> = {
      'title': this.title,
      'fileName': `${this.subtitle} (${statusText})`,
      'progressValue': nextProgress
    };
    const template: notificationManager.NotificationTemplate = {
      name: TEMPLATE_NAME,
      data: data
    };
    const request: notificationManager.NotificationRequest = {
      id: this.notificationId,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: {
          typeCode: LIVE_VIEW_TYPE_CODE,
          title: this.title,
          text: statusText
        }
      },
      template: template
    };
    try {
      await notificationManager.publish(request);
      this.publishCount += 1;
      this.lastPublishTs = now;
      if (!this.backgroundMode) {
        this.notifyState();
      }
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      this.failCount += 1;
      const code: number = typeof err.code === 'number' ? err.code : -1;
      this.emit('notification_refresh_failed', `状态通知更新失败: ${code} ${err.message || String(error)}`, code, false);
    }
  }

  private formatStatusText(now: number): string {
    this.pruneSamples(now);
    let totalBytes: number = 0;
    for (let i: number = 0; i < this.samples.length; i++) {
      totalBytes += this.samples[i].bytes;
    }
    const connText: string = this.connected ? '已连接' : '重连中';
    const rateKb: number = Math.round((totalBytes / 1024) * 10) / 10;
    const elapsedSec: number = this.startedAtTs > 0 ? Math.max(0, Math.floor((now - this.startedAtTs) / 1000)) : 0;
    const mins: number = Math.floor(elapsedSec / 60);
    const secs: number = elapsedSec % 60;
    const durationText: string = mins > 0 ? `${mins}m${secs}s` : `${secs}s`;
    return `${connText} · ${rateKb} KB/min · ${durationText}`;
  }

  private pruneSamples(now: number): void {
    const cutoff: number = now - 60000;
    while (this.samples.length > 0 && this.samples[0].ts < cutoff) {
      this.samples.shift();
    }
  }

  private ownsTaskEvent(id: number): boolean {
    return (this.taskOwned || this.taskStarting) && (this.taskId < 0 || this.taskId === id);
  }

  private emit(type: string, message: string, code: number, intentionalStop: boolean): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}s', type, message);
    if (this.onEvent !== undefined) {
      try {
        this.onEvent(type, message, code, intentionalStop);
      } catch (_ignored) {
      }
    }
    this.notifyState();
  }

  private notifyState(): void {
    if (this.onStateChange !== undefined) {
      try {
        this.onStateChange();
      } catch (_ignored) {
      }
    }
  }

  private enqueue<T>(action: () => Promise<T>): Promise<T> {
    const op: Promise<T> = this.operationTail.then(action);
    this.operationTail = op.then((): void => {}, (): void => {});
    return op;
  }
}

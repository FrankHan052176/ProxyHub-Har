import common from '@ohos.app.ability.common';
import wantAgent from '@ohos.app.ability.wantAgent';
import { BusinessError } from '@ohos.base';
import hilog from '@ohos.hilog';
import statistics from '@ohos.net.statistics';
import process from '@ohos.process';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import { AdaptiveLoopbackChannel } from './AdaptiveLoopbackChannel';
import {
  createInitialSnapshot,
  KeepAliveErrorInfo,
  ProxyKeepAliveConfig,
  ProxyKeepAliveEvent,
  ProxyKeepAliveSnapshot
} from './KeepAliveTypes';
import { LiveViewNotifier, LiveViewPublishResult, LiveViewStatusInput } from './LiveViewNotifier';

const LOG_DOMAIN: number = 0x1235;
const LOG_TAG: string = 'ProxyKeepAliveHar';
const START_RETRY_DELAYS_MS: number[] = [350, 900];

interface ExternalByteSample {
  ts: number;
  bytes: number;
}

export class ProxyKeepAliveManager {
  private readonly context: common.UIAbilityContext;
  private readonly config: ProxyKeepAliveConfig;
  private readonly bundleName: string;
  private readonly abilityName: string;
  private readonly endpoint: string;
  private readonly observeSuspend: boolean;
  private readonly notifier: LiveViewNotifier;
  private channel: AdaptiveLoopbackChannel | undefined = undefined;
  private state: ProxyKeepAliveSnapshot;
  private operationTail: Promise<void> = Promise.resolve();

  private taskId: number = -1;
  private notificationId: number = -1;
  private taskOwned: boolean = false;
  private taskStarting: boolean = false;
  private taskWasCancelled: boolean = false;
  private cancelListening: boolean = false;
  private activeListening: boolean = false;
  private suspendListening: boolean = false;
  private stopping: boolean = false;
  private externalConnected: boolean = false;
  private backgroundMode: boolean = false;
  private externalSamples: ExternalByteSample[] = [];

  private readonly onTaskCancel = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (!this.ownsTaskEvent(info.id)) {
      return;
    }
    this.taskWasCancelled = true;
    this.taskOwned = false;
    this.taskId = -1;
    this.state.running = false;
    this.state.taskState = `cancelled(${info.reason})`;
    this.notifier.stop();
    this.emit('continuous_task_cancel', `长时任务被系统取消 reason=${info.reason}`, info.reason, {
      'taskId': info.id,
      'reason': info.reason,
      'detailedReason': info.detailedReason === undefined ? -1 : info.detailedReason,
      'intentionalStop': this.stopping
    });
  };

  private readonly onTaskSuspend = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (!this.ownsTaskEvent(info.continuousTaskId)) {
      return;
    }
    this.state.taskState = info.suspendState ? `suspended(${info.suspendReason})` : 'active';
    this.emit('continuous_task_suspend', `长时任务暂停状态变更 suspend=${info.suspendState}`, info.suspendReason, {
      'taskId': info.continuousTaskId,
      'suspendState': info.suspendState,
      'reason': info.suspendReason
    });
  };

  private readonly onTaskActive = (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (!this.ownsTaskEvent(info.id)) {
      return;
    }
    this.state.taskState = 'active';
    this.emit('continuous_task_active', `长时任务已激活 taskId=${info.id}`, 0, {
      'taskId': info.id
    });
  };

  constructor(context: common.UIAbilityContext, config: ProxyKeepAliveConfig) {
    this.context = context;
    this.config = config;
    this.bundleName = config.bundleName !== undefined && config.bundleName.length > 0
      ? config.bundleName : context.abilityInfo.bundleName;
    this.abilityName = config.abilityName !== undefined && config.abilityName.length > 0
      ? config.abilityName : context.abilityInfo.name;
    this.endpoint = config.endpoint !== undefined ? config.endpoint : 'ws://127.0.0.1:33771';
    this.observeSuspend = config.observeSuspend === true;
    this.notifier = new LiveViewNotifier(config.notification);
    this.state = createInitialSnapshot(process.uid, this.endpoint);
  }

  getSnapshot(): ProxyKeepAliveSnapshot {
    const elapsedSeconds: number = this.state.startedAtTs === 0 ? 0 :
      (Date.now() - this.state.startedAtTs) / 1000;
    const channel: AdaptiveLoopbackChannel | undefined = this.channel;
    return {
      running: this.state.running,
      uid: this.state.uid,
      taskId: this.taskId,
      notificationId: this.notificationId,
      taskState: this.state.taskState,
      connected: channel !== undefined ? channel.isConnected() : this.externalConnected,
      endpoint: this.endpoint,
      startedAtTs: this.state.startedAtTs,
      elapsedSeconds: elapsedSeconds,
      windowBytes: channel !== undefined ? channel.getWindowBytes() : this.getExternalWindowBytes(),
      totalBusinessBytes: channel !== undefined ? channel.getTotalBusinessBytes() : this.state.totalBusinessBytes,
      totalKeepAliveSentBytes: channel !== undefined ? channel.getTotalSentBytes() : this.state.totalKeepAliveSentBytes,
      totalKeepAliveReceivedBytes: channel !== undefined ? channel.getTotalReceivedBytes() : this.state.totalKeepAliveReceivedBytes,
      keepAliveEchoCount: channel !== undefined ? channel.getEchoCount() : this.state.keepAliveEchoCount,
      uidRxBytes: this.state.uidRxBytes,
      uidTxBytes: this.state.uidTxBytes,
      uidStatsError: this.state.uidStatsError,
      liveViewSupported: this.notifier.isTemplateSupported(),
      notificationPublishCount: this.notifier.getPublishCount(),
      notificationFailCount: this.notifier.getFailCount(),
      lastNotificationTs: this.notifier.getLastPublishTs(),
      lastProgressValue: this.notifier.getLastProgressValue(),
      lastNotificationError: this.notifier.getLastError(),
      reconnectCount: channel !== undefined ? channel.getReconnectCount() : this.state.reconnectCount,
      lastEvent: this.state.lastEvent
    };
  }

  /**
   * Optional connection state setter for host apps that manage their own local socket
   * (endpoint: '') so the LiveView notification reflects real connection status.
   */
  setExternalConnected(connected: boolean): void {
    this.externalConnected = connected;
    this.notifyStateChange();
  }

  /**
   * Marks whether the host app is in background so routine LiveView refreshes skip
   * redundant UI snapshot notifications while keeping logs, errors, and state changes active.
   */
  setBackgroundMode(background: boolean): void {
    this.backgroundMode = background;
  }

  /**
   * Host apps should report real ProxyHub traffic bytes here so the adaptive floor
   * avoids sending unnecessary loopback keep-alive frames when real traffic is active.
   */
  reportBusinessBytes(bytes: number): void {
    if (this.channel !== undefined) {
      this.channel.reportBusinessBytes(bytes);
    } else if (Number.isFinite(bytes) && bytes > 0) {
      const whole: number = Math.floor(bytes);
      const now: number = Date.now();
      this.state.totalBusinessBytes += whole;
      const len: number = this.externalSamples.length;
      if (len > 0 && now - this.externalSamples[len - 1].ts < 1000) {
        this.externalSamples[len - 1].bytes += whole;
      } else {
        this.externalSamples.push({ ts: now, bytes: whole });
      }
      this.state.windowBytes = this.getExternalWindowBytes(now);
    }
  }

  start(): Promise<ProxyKeepAliveSnapshot> {
    return this.enqueue(async (): Promise<ProxyKeepAliveSnapshot> => {
      if (this.state.running && this.taskOwned && this.state.taskState === 'active') {
        return this.getSnapshot();
      }
      this.stopping = false;
      this.taskWasCancelled = false;
      this.externalSamples = [];
      this.state.startedAtTs = Date.now();
      this.state.taskState = 'starting';

      try {
        await this.notifier.checkSupport();
        await this.startContinuousTask();

        if (this.endpoint.length > 0 && this.channel === undefined) {
          this.channel = new AdaptiveLoopbackChannel(
            this.endpoint,
            this.config.trafficFloor,
            this.config.autoReconnect !== false,
            {
              onConnected: (): void => {
                this.emit('channel_connected', `已连接本地保活通道 ${this.endpoint}`, 0);
              },
              onDisconnected: (code: number, reason: string): void => {
                this.emit('channel_disconnected', `本地保活通道断开 code=${code} ${reason}`, code);
              },
              onEchoReceived: (bytes: number): void => {
                this.state.windowBytes = this.channel !== undefined ? this.channel.getWindowBytes() : this.state.windowBytes;
                this.notifyStateChange();
                if (this.channel !== undefined && this.channel.getEchoCount() === 1) {
                  this.emit('channel_first_echo', `收到首次本地回环回执 bytes=${bytes}`, 0, { 'bytes': bytes });
                }
              },
              onError: (stage: string, error: KeepAliveErrorInfo): void => {
                this.emit(stage, `${stage}: ${error.code} ${error.message}`, error.code);
              },
              onTrafficUpdated: (windowBytes: number): void => {
                this.state.windowBytes = windowBytes;
              }
            }
          );
          await this.channel.start();
        }

        await this.sampleUidStats();
        this.state.running = true;
        await this.notifier.start(
          this.notificationId,
          (): LiveViewStatusInput => this.buildLiveViewStatus(),
          (res: LiveViewPublishResult): void => {
            this.handleLiveViewResult(res);
          }
        );
        this.emit('started', 'DATA_TRANSFER + 实况窗进度刷新 + 自适应回环保活已启动', 0, {
          'taskId': this.taskId,
          'notificationId': this.notificationId,
          'refreshIntervalMs': this.notifier.getRefreshIntervalMs()
        });
        return this.getSnapshot();
      } catch (error) {
        const info: KeepAliveErrorInfo = this.toErrorInfo(error as BusinessError);
        this.emit('start_failed', `启动失败: ${info.code} ${info.message}`, info.code);
        await this.cleanup();
        throw error as Error;
      }
    });
  }

  /**
   * Re-acquires DATA_TRANSFER + LiveView if the continuous task was cancelled or failed transiently
   * (e.g., when called from UIAbility.onForeground()), without tearing down an existing loopback channel.
   */
  ensureContinuousTask(): Promise<ProxyKeepAliveSnapshot> {
    return this.enqueue(async (): Promise<ProxyKeepAliveSnapshot> => {
      if (this.taskOwned && this.state.taskState === 'active' && this.state.running) {
        return this.getSnapshot();
      }
      this.stopping = false;
      this.taskWasCancelled = false;
      if (this.state.startedAtTs === 0) {
        this.state.startedAtTs = Date.now();
      }
      this.state.taskState = 'starting';
      try {
        await this.notifier.checkSupport();
        await this.startContinuousTask();
        await this.sampleUidStats();
        this.state.running = true;
        await this.notifier.start(
          this.notificationId,
          (): LiveViewStatusInput => this.buildLiveViewStatus(),
          (res: LiveViewPublishResult): void => {
            this.handleLiveViewResult(res);
          }
        );
        this.notifyStateChange();
        return this.getSnapshot();
      } catch (error) {
        const info: KeepAliveErrorInfo = this.toErrorInfo(error as BusinessError);
        this.state.taskState = `failed(${info.code})`;
        this.state.running = false;
        this.emit('continuous_task_failed', `DATA_TRANSFER 申请失败: ${info.code} ${info.message}`, info.code);
        this.notifyStateChange();
        throw error as Error;
      }
    });
  }

  refreshNotificationNow(): Promise<LiveViewPublishResult> {
    return this.sampleUidStats().then((): Promise<LiveViewPublishResult> => {
      return this.notifier.publishNow(this.buildLiveViewStatus());
    });
  }

  refreshUidStats(): Promise<void> {
    return this.sampleUidStats();
  }

  stop(): Promise<ProxyKeepAliveSnapshot> {
    return this.enqueue(async (): Promise<ProxyKeepAliveSnapshot> => {
      this.stopping = true;
      await this.cleanup();
      this.emit('stopped', '保活模块已停止', 0);
      return this.getSnapshot();
    });
  }

  private async cleanup(): Promise<void> {
    this.state.running = false;
    this.notifier.stop();
    if (this.channel !== undefined) {
      const ch: AdaptiveLoopbackChannel = this.channel;
      this.channel = undefined;
      await ch.stop();
    }
    try {
      await this.stopContinuousTask();
    } catch (error) {
      const info: KeepAliveErrorInfo = this.toErrorInfo(error as BusinessError);
      this.emit('stop_task_failed', `停止长时任务失败: ${info.code} ${info.message}`, info.code);
    }
    this.removeTaskListeners();
    this.stopping = false;
    this.notifyStateChange();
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
            throw new Error('长时任务在申请期间已被取消');
          }
          this.taskOwned = true;
          this.state.taskState = 'active';
          this.emit('continuous_task_started', `DATA_TRANSFER 申请成功 taskId=${this.taskId} notificationId=${this.notificationId}`, 0, {
            'taskId': this.taskId,
            'notificationId': this.notificationId,
            'slotType': task.slotType,
            'contentType': task.contentType,
            'attempt': attempt + 1
          });
          return;
        } catch (error) {
          lastError = error as Error;
          const info: KeepAliveErrorInfo = this.toErrorInfo(error as BusinessError);
          hilog.warn(
            LOG_DOMAIN,
            LOG_TAG,
            'startBackgroundRunning attempt=%{public}d/%{public}d failed code=%{public}d msg=%{public}s',
            attempt + 1,
            maxAttempts,
            info.code,
            info.message
          );
          if (attempt + 1 < maxAttempts) {
            await this.clearStaleContinuousTasks();
            const delayMs: number = START_RETRY_DELAYS_MS[attempt];
            await new Promise<void>((resolve): void => {
              setTimeout((): void => resolve(), delayMs);
            });
          }
        }
      }
      throw lastError !== undefined ? lastError : new Error('DATA_TRANSFER 启动失败');
    } finally {
      this.taskStarting = false;
    }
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

  private async clearStaleContinuousTasks(): Promise<void> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(this.context, true);
      for (let i: number = 0; i < tasks.length; i++) {
        const t = tasks[i];
        if (t.backgroundModes.indexOf('dataTransfer') >= 0 && t.abilityName === this.abilityName) {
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
    this.state.taskState = 'stopped';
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

  private async sampleUidStats(): Promise<void> {
    try {
      const values: number[] = await Promise.all([
        statistics.getUidRxBytes(this.state.uid),
        statistics.getUidTxBytes(this.state.uid)
      ]);
      if (Number.isFinite(values[0]) && Number.isFinite(values[1]) && values[0] >= 0 && values[1] >= 0) {
        this.state.uidRxBytes = values[0];
        this.state.uidTxBytes = values[1];
        this.state.uidStatsError = '';
      }
    } catch (error) {
      const info: KeepAliveErrorInfo = this.toErrorInfo(error as BusinessError);
      this.state.uidRxBytes = -1;
      this.state.uidTxBytes = -1;
      this.state.uidStatsError = `${info.code}: ${info.message}`;
    }
  }

  private buildLiveViewStatus(): LiveViewStatusInput {
    const snap: ProxyKeepAliveSnapshot = this.getSnapshot();
    const windowMs: number = this.channel !== undefined ? this.channel.getWindowMs() : 60000;
    const normalizedPerMin: number = windowMs > 0
      ? Math.round(snap.windowBytes * (60000 / windowMs))
      : snap.windowBytes;
    return {
      connected: snap.connected,
      windowBytesPerMin: normalizedPerMin,
      elapsedSeconds: snap.elapsedSeconds,
      taskState: snap.taskState
    };
  }

  private getExternalWindowBytes(now: number = Date.now()): number {
    const cutoff: number = now - 60000;
    while (this.externalSamples.length > 0 && this.externalSamples[0].ts < cutoff) {
      this.externalSamples.shift();
    }
    let total: number = 0;
    for (let i: number = 0; i < this.externalSamples.length; i++) {
      total += this.externalSamples[i].bytes;
    }
    return total;
  }

  private handleLiveViewResult(res: LiveViewPublishResult): void {
    this.sampleUidStats().catch((): void => {});
    if (res.ok) {
      this.emit('liveview_refreshed', `实况窗进度刷新成功 ${res.progressValue}% (${res.text})`, 0, {
        'progressValue': res.progressValue,
        'publishCount': this.notifier.getPublishCount(),
        'text': res.text
      });
    } else {
      const code: number = res.error !== undefined ? res.error.code : -1;
      const msg: string = res.error !== undefined ? res.error.message : 'unknown';
      this.emit('liveview_refresh_failed', `实况窗进度刷新失败: ${code} ${msg}`, code, {
        'failCount': this.notifier.getFailCount()
      });
    }
  }

  private ownsTaskEvent(id: number): boolean {
    return (this.taskOwned || this.taskStarting) && (this.taskId < 0 || this.taskId === id);
  }

  private emit(
    type: string,
    message: string,
    code?: number,
    detail?: Record<string, string | number | boolean>
  ): void {
    this.state.lastEvent = type;
    const event: ProxyKeepAliveEvent = {
      type: type,
      ts: Date.now(),
      message: message,
      code: code,
      detail: detail
    };
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}s', type, message);
    if (this.config.onEvent !== undefined) {
      try {
        this.config.onEvent(event);
      } catch (_ignored) {
      }
    }
    if (this.backgroundMode && type === 'liveview_refreshed') {
      return;
    }
    this.notifyStateChange();
  }

  private notifyStateChange(): void {
    if (this.config.onStateChange !== undefined) {
      try {
        this.config.onStateChange(this.getSnapshot());
      } catch (_ignored) {
      }
    }
  }

  private enqueue<T>(action: () => Promise<T>): Promise<T> {
    const op: Promise<T> = this.operationTail.then(action);
    this.operationTail = op.then((): void => {}, (): void => {});
    return op;
  }

  private toErrorInfo(error: BusinessError): KeepAliveErrorInfo {
    return {
      code: typeof error.code === 'number' ? error.code : -1,
      message: typeof error.message === 'string' ? error.message : String(error)
    };
  }
}

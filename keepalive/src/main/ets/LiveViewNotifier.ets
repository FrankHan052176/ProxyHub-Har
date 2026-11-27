import { BusinessError } from '@ohos.base';
import notificationManager from '@ohos.notificationManager';
import { KeepAliveErrorInfo, LiveViewNotificationConfig } from './KeepAliveTypes';

export interface LiveViewStatusInput {
  connected: boolean;
  windowBytesPerMin: number;
  elapsedSeconds: number;
  taskState: string;
}

export interface LiveViewPublishResult {
  ok: boolean;
  progressValue: number;
  text: string;
  ts: number;
  error?: KeepAliveErrorInfo;
}

const DEFAULT_REFRESH_MS: number = 120000;
const MIN_REFRESH_MS: number = 15000;
const MAX_REFRESH_MS: number = 300000; // <= 5 min so even ~1.8x screen-off timer drift stays < 10 min ANS timeout.
const TEMPLATE_NAME: string = 'downloadTemplate';
const LIVE_VIEW_TYPE_CODE: number = 8;

export class LiveViewNotifier {
  private readonly title: string;
  private readonly fileName: string;
  private readonly refreshIntervalMs: number;
  private notificationId: number = -1;
  private timerId: number = -1;
  private publishCount: number = 0;
  private failCount: number = 0;
  private lastPublishTs: number = 0;
  private lastProgressValue: number = 0;
  private lastError: string = '';
  private templateSupported: boolean | undefined = undefined;
  private pendingPublish: Promise<LiveViewPublishResult> | undefined = undefined;

  constructor(config: LiveViewNotificationConfig) {
    this.title = config.title.length > 0 ? config.title : 'ProxyHub 后台连接';
    this.fileName = config.fileName.length > 0 ? config.fileName : '本地代理保活通道';
    const rawInterval: number = config.refreshIntervalMs === undefined ? DEFAULT_REFRESH_MS : config.refreshIntervalMs;
    if (!Number.isFinite(rawInterval) || rawInterval < MIN_REFRESH_MS || rawInterval > MAX_REFRESH_MS) {
      throw new Error(`refreshIntervalMs 必须在 ${MIN_REFRESH_MS}..${MAX_REFRESH_MS} 毫秒之间（严格小于 10 分钟）`);
    }
    this.refreshIntervalMs = Math.floor(rawInterval);
  }

  getRefreshIntervalMs(): number {
    return this.refreshIntervalMs;
  }

  isTemplateSupported(): boolean | undefined {
    return this.templateSupported;
  }

  getPublishCount(): number {
    return this.publishCount;
  }

  getFailCount(): number {
    return this.failCount;
  }

  getLastPublishTs(): number {
    return this.lastPublishTs;
  }

  getLastProgressValue(): number {
    return this.lastProgressValue;
  }

  getLastError(): string {
    return this.lastError;
  }

  async checkSupport(): Promise<boolean> {
    try {
      const supported: boolean = await notificationManager.isSupportTemplate(TEMPLATE_NAME);
      this.templateSupported = supported;
      return supported;
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      this.templateSupported = false;
      this.lastError = `${typeof err.code === 'number' ? err.code : -1}: ${err.message || String(error)}`;
      return false;
    }
  }

  start(
    notificationId: number,
    statusProvider: () => LiveViewStatusInput,
    onResult: (result: LiveViewPublishResult) => void
  ): Promise<LiveViewPublishResult> {
    this.stop();
    this.notificationId = notificationId;
    this.publishCount = 0;
    this.failCount = 0;
    this.lastPublishTs = 0;
    this.lastProgressValue = 0;
    this.lastError = '';

    this.timerId = setInterval((): void => {
      this.publishNow(statusProvider()).then((res: LiveViewPublishResult): void => {
        onResult(res);
      });
    }, this.refreshIntervalMs);

    return this.publishNow(statusProvider()).then((res: LiveViewPublishResult): LiveViewPublishResult => {
      onResult(res);
      return res;
    });
  }

  async publishNow(status: LiveViewStatusInput): Promise<LiveViewPublishResult> {
    if (this.pendingPublish !== undefined) {
      return this.pendingPublish;
    }
    const op: Promise<LiveViewPublishResult> = this.doPublish(status);
    this.pendingPublish = op;
    op.then((): void => {
      this.pendingPublish = undefined;
    }, (): void => {
      this.pendingPublish = undefined;
    });
    return op;
  }

  stop(): void {
    if (this.timerId !== -1) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    this.notificationId = -1;
  }

  private async doPublish(status: LiveViewStatusInput): Promise<LiveViewPublishResult> {
    const now: number = Date.now();
    if (this.notificationId < 0) {
      const error: KeepAliveErrorInfo = { code: -1, message: 'notificationId 未初始化' };
      this.failCount += 1;
      this.lastError = `${error.code}: ${error.message}`;
      return { ok: false, progressValue: this.lastProgressValue, text: '', ts: now, error: error };
    }
    // Keep progress strictly in 1..99 while running: >=100 removes the downloadTemplate progress ring.
    const nextProgress: number = ((this.publishCount) % 99) + 1;
    const text: string = this.formatStatusText(status);
    const data: Record<string, Object> = {
      'title': this.title,
      'fileName': `${this.fileName} (${text})`,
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
          text: text
        }
      },
      template: template
    };
    try {
      await notificationManager.publish(request);
      this.publishCount += 1;
      this.lastPublishTs = now;
      this.lastProgressValue = nextProgress;
      this.lastError = '';
      return { ok: true, progressValue: nextProgress, text: text, ts: now };
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      const info: KeepAliveErrorInfo = {
        code: typeof err.code === 'number' ? err.code : -1,
        message: typeof err.message === 'string' ? err.message : String(error)
      };
      this.failCount += 1;
      this.lastError = `${info.code}: ${info.message}`;
      return { ok: false, progressValue: this.lastProgressValue, text: text, ts: now, error: info };
    }
  }

  private formatStatusText(status: LiveViewStatusInput): string {
    const connText: string = status.connected ? '已连接' : '待连接';
    const rateKb: number = Math.round((status.windowBytesPerMin / 1024) * 10) / 10;
    const mins: number = Math.floor(status.elapsedSeconds / 60);
    const secs: number = Math.floor(status.elapsedSeconds % 60);
    const durationText: string = mins > 0 ? `${mins}m${secs}s` : `${secs}s`;
    return `${connText} · ${rateKb} KB/min · ${durationText}`;
  }
}

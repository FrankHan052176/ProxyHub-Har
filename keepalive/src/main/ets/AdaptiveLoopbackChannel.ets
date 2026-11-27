import { BusinessError } from '@ohos.base';
import webSocket from '@ohos.net.webSocket';
import { KeepAliveErrorInfo, TrafficFloorConfig } from './KeepAliveTypes';

interface ByteSample {
  ts: number;
  bytes: number;
}

export interface LoopbackChannelCallbacks {
  onConnected: () => void;
  onDisconnected: (code: number, reason: string) => void;
  onEchoReceived: (bytes: number) => void;
  onError: (stage: string, error: KeepAliveErrorInfo) => void;
  onTrafficUpdated: (windowBytes: number) => void;
}

const DEFAULT_WINDOW_MS: number = 30000;
const DEFAULT_MIN_BYTES_PER_WINDOW: number = 18432; // 18 KB / 30s -> guarantees >=20 KB in every 60s OS window
const DEFAULT_TICK_INTERVAL_MS: number = 15000;
const DEFAULT_CHUNK_BYTES: number = 10240; // 10 KB echo round-trip = 20,480 B TX+RX in a single wake-up
const RECONNECT_BACKOFF_MS: number[] = [1000, 2000, 5000, 10000];

export class AdaptiveLoopbackChannel {
  private readonly endpoint: string;
  private readonly enabled: boolean;
  private readonly windowMs: number;
  private readonly minBytesPerWindow: number;
  private readonly tickIntervalMs: number;
  private readonly chunkBytes: number;
  private readonly autoReconnect: boolean;
  private readonly callbacks: LoopbackChannelCallbacks;

  private client: webSocket.WebSocket | undefined = undefined;
  private connected: boolean = false;
  private active: boolean = false;
  private tickTimer: number = -1;
  private reconnectTimer: number = -1;
  private reconnectAttempts: number = 0;
  private reconnectCount: number = 0;
  private pendingSend: Promise<void> | undefined = undefined;
  private samples: ByteSample[] = [];
  private totalBusinessBytes: number = 0;
  private totalSentBytes: number = 0;
  private totalReceivedBytes: number = 0;
  private echoCount: number = 0;
  private cachedPayload: string = '';

  constructor(
    endpoint: string,
    trafficFloor: TrafficFloorConfig | undefined,
    autoReconnect: boolean,
    callbacks: LoopbackChannelCallbacks
  ) {
    this.endpoint = endpoint;
    this.enabled = trafficFloor?.enabled !== false;
    this.windowMs = trafficFloor?.windowMs !== undefined ? Math.floor(trafficFloor.windowMs) : DEFAULT_WINDOW_MS;
    this.minBytesPerWindow = trafficFloor?.minBytesPerWindow !== undefined
      ? Math.floor(trafficFloor.minBytesPerWindow) : DEFAULT_MIN_BYTES_PER_WINDOW;
    this.tickIntervalMs = trafficFloor?.tickIntervalMs !== undefined
      ? Math.floor(trafficFloor.tickIntervalMs) : DEFAULT_TICK_INTERVAL_MS;
    this.chunkBytes = trafficFloor?.chunkBytes !== undefined
      ? Math.floor(trafficFloor.chunkBytes) : DEFAULT_CHUNK_BYTES;
    this.autoReconnect = autoReconnect;
    this.callbacks = callbacks;

    if (this.windowMs < 10000) {
      throw new Error('trafficFloor.windowMs 至少为 10000 ms');
    }
    if (this.minBytesPerWindow < 0) {
      throw new Error('trafficFloor.minBytesPerWindow 不能为负数');
    }
    if (this.tickIntervalMs < 1000 || this.tickIntervalMs > this.windowMs) {
      throw new Error('trafficFloor.tickIntervalMs 必须在 1000..windowMs 之间');
    }
    if (this.chunkBytes < 256 || this.chunkBytes > 65536) {
      throw new Error('trafficFloor.chunkBytes 必须在 256..65536 之间');
    }
    this.cachedPayload = 'K'.repeat(this.chunkBytes);
  }

  isConnected(): boolean {
    return this.connected;
  }

  getWindowBytes(now: number = Date.now()): number {
    this.pruneSamples(now);
    let total: number = 0;
    for (let i: number = 0; i < this.samples.length; i++) {
      total += this.samples[i].bytes;
    }
    return total;
  }

  getWindowMs(): number {
    return this.windowMs;
  }

  getTotalBusinessBytes(): number {
    return this.totalBusinessBytes;
  }

  getTotalSentBytes(): number {
    return this.totalSentBytes;
  }

  getTotalReceivedBytes(): number {
    return this.totalReceivedBytes;
  }

  getEchoCount(): number {
    return this.echoCount;
  }

  getReconnectCount(): number {
    return this.reconnectCount;
  }

  reportBusinessBytes(bytes: number): void {
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return;
    }
    const whole: number = Math.floor(bytes);
    this.totalBusinessBytes += whole;
    this.pushSample(whole);
  }

  async start(): Promise<void> {
    this.active = true;
    this.reconnectAttempts = 0;
    this.samples = [];
    if (this.endpoint.length > 0) {
      await this.connectOnce();
    }
    if (this.enabled && this.endpoint.length > 0) {
      this.startTickLoop();
    }
  }

  async stop(): Promise<void> {
    this.active = false;
    this.clearTimers();
    if (this.pendingSend !== undefined) {
      try {
        await this.pendingSend;
      } catch (_ignored) {
        // Already reported in sendKeepAliveFrame.
      }
    }
    await this.closeClient();
  }

  private startTickLoop(): void {
    if (this.tickTimer !== -1) {
      clearInterval(this.tickTimer);
    }
    this.tickTimer = setInterval((): void => {
      this.evaluateAndTopUp();
    }, this.tickIntervalMs);
  }

  private evaluateAndTopUp(): void {
    if (!this.active || !this.enabled || !this.connected || this.client === undefined) {
      return;
    }
    if (this.pendingSend !== undefined) {
      return;
    }
    const currentWindowBytes: number = this.getWindowBytes();
    if (currentWindowBytes >= this.minBytesPerWindow) {
      return;
    }
    // Send at most one capped frame per tick; an echo round-trip accounts for ~2x frame size (TX + RX).
    const deficit: number = this.minBytesPerWindow - currentWindowBytes;
    const targetSendBytes: number = Math.min(this.chunkBytes, Math.max(1024, Math.ceil(deficit / 2)));
    const frame: string = targetSendBytes === this.chunkBytes
      ? this.cachedPayload
      : this.cachedPayload.substring(0, targetSendBytes);

    const activeClient: webSocket.WebSocket = this.client;
    const op: Promise<void> = this.sendKeepAliveFrame(activeClient, frame);
    this.pendingSend = op;
    op.then((): void => {
      this.pendingSend = undefined;
    }, (): void => {
      this.pendingSend = undefined;
    });
  }

  private async sendKeepAliveFrame(client: webSocket.WebSocket, frame: string): Promise<void> {
    try {
      const accepted: boolean = await client.send(frame);
      if (!accepted) {
        throw new Error('WebSocket.send 返回 false');
      }
      if (this.client === client && this.active) {
        this.totalSentBytes += frame.length;
        this.pushSample(frame.length);
      }
    } catch (error) {
      this.callbacks.onError('keepalive_send_failed', this.toErrorInfo(error as BusinessError));
    }
  }

  private async connectOnce(): Promise<void> {
    await this.closeClient();
    const client: webSocket.WebSocket = webSocket.createWebSocket();
    this.client = client;

    await new Promise<void>((resolve, reject): void => {
      let settled: boolean = false;
      client.on('open', (error: BusinessError): void => {
        if (this.client !== client) {
          if (!settled) {
            settled = true;
            reject(new Error('连接已被替换'));
          }
          return;
        }
        if (error) {
          if (!settled) {
            settled = true;
            reject(error);
          }
          return;
        }
        this.connected = true;
        this.reconnectAttempts = 0;
        this.callbacks.onConnected();
        if (!settled) {
          settled = true;
          resolve();
        }
      });

      client.on('message', (error: BusinessError, data: string | ArrayBuffer): void => {
        if (this.client !== client || !this.active) {
          return;
        }
        if (error) {
          this.callbacks.onError('receive_failed', this.toErrorInfo(error));
          return;
        }
        const bytes: number = typeof data === 'string' ? this.utf8ByteLength(data) : data.byteLength;
        this.totalReceivedBytes += bytes;
        this.echoCount += 1;
        this.pushSample(bytes);
        this.callbacks.onEchoReceived(bytes);
      });

      client.on('close', (error: BusinessError, reason: webSocket.CloseResult): void => {
        if (this.client !== client) {
          return;
        }
        this.client = undefined;
        const wasConnected: boolean = this.connected;
        this.connected = false;
        if (!settled) {
          settled = true;
          reject(error ? error : new Error(`连接在握手前关闭(${reason.code})`));
        }
        if (error) {
          this.callbacks.onError('socket_close_error', this.toErrorInfo(error));
        } else if (wasConnected) {
          this.callbacks.onDisconnected(reason.code, reason.reason);
        }
        if (this.active && this.autoReconnect) {
          this.scheduleReconnect();
        }
      });

      client.on('error', (error: BusinessError): void => {
        if (this.client !== client) {
          return;
        }
        const info: KeepAliveErrorInfo = this.toErrorInfo(error);
        this.callbacks.onError('socket_error', info);
        if (!settled) {
          settled = true;
          reject(error);
        }
      });

      client.connect(this.endpoint, { proxy: 'no-proxy', pingInterval: 0 }).then((accepted: boolean): void => {
        if (!accepted && !settled) {
          settled = true;
          reject(new Error('WebSocket.connect 返回 false'));
        }
      }, (error: BusinessError): void => {
        if (!settled) {
          settled = true;
          reject(error);
        }
      });
    });
  }

  private scheduleReconnect(): void {
    if (!this.active || this.reconnectTimer !== -1) {
      return;
    }
    const idx: number = Math.min(this.reconnectAttempts, RECONNECT_BACKOFF_MS.length - 1);
    const delayMs: number = RECONNECT_BACKOFF_MS[idx];
    this.reconnectAttempts += 1;
    this.reconnectTimer = setTimeout((): void => {
      this.reconnectTimer = -1;
      if (!this.active || this.connected) {
        return;
      }
      this.reconnectCount += 1;
      this.connectOnce().catch((error: BusinessError): void => {
        this.callbacks.onError('reconnect_failed', this.toErrorInfo(error));
        if (this.active && this.autoReconnect) {
          this.scheduleReconnect();
        }
      });
    }, delayMs);
  }

  private async closeClient(): Promise<void> {
    const client: webSocket.WebSocket | undefined = this.client;
    if (client === undefined) {
      this.connected = false;
      return;
    }
    this.client = undefined;
    this.connected = false;
    try {
      await client.close();
    } catch (error) {
      this.callbacks.onError('socket_close_failed', this.toErrorInfo(error as BusinessError));
    }
  }

  private clearTimers(): void {
    if (this.tickTimer !== -1) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
    if (this.reconnectTimer !== -1) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  private pushSample(bytes: number): void {
    const now: number = Date.now();
    this.samples.push({ ts: now, bytes: bytes });
    const windowBytes: number = this.getWindowBytes(now);
    this.callbacks.onTrafficUpdated(windowBytes);
  }

  private pruneSamples(now: number): void {
    const cutoff: number = now - this.windowMs;
    while (this.samples.length > 0 && this.samples[0].ts < cutoff) {
      this.samples.shift();
    }
  }

  private utf8ByteLength(text: string): number {
    let bytes: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code < 0x80) {
        bytes += 1;
      } else if (code < 0x800) {
        bytes += 2;
      } else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length &&
        text.charCodeAt(i + 1) >= 0xDC00 && text.charCodeAt(i + 1) <= 0xDFFF) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  private toErrorInfo(error: BusinessError): KeepAliveErrorInfo {
    return {
      code: typeof error.code === 'number' ? error.code : -1,
      message: typeof error.message === 'string' ? error.message : String(error)
    };
  }
}

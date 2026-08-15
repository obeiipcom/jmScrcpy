import { AbilityConstant, UIAbility, Want, wantAgent, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { audio } from '@kit.AudioKit';
import { preferences } from '@kit.ArkData';
import audioCapture from 'libentry.so';

const TAG: string = 'EntryAbility';
const DOMAIN: number = 0x0000;

/**
 * 主入口（双模式，v1.0.6 起合并原 AudioCaptureAbility）。
 *
 * - 展示模式（桌面图标点击，无参数）：加载 Index 服务信息页（含四语言）。
 * - 采集模式（电脑端 `aa start --pb start true`）：加载服务页 Index 后
 *   moveAbilityToBackground；AVScreenCapture 内录音频经 TCP
 *   推流到电脑（链路见 audio_capture.cpp）。
 * - 恢复模式（电脑端 `aa start --pi restoreVolume <n>`）：把媒体音量设为 n
 *   后自动退出（不采集、不弹授权窗、不申请长时任务）。
 *
 * 合并原因（2026-08-15）：UIAbility 各自产生独立任务卡片，原两个 Ability
 * 会让最近任务列表出现两个 jmScrcpy（一个空白采集页、一个服务页）；
 * excludeFromMissions 仅系统应用生效（SDK schema 注明 For system
 * application only），missionAffinity 本 SDK 不支持。合并为单 Ability 后
 * 只有一个任务，采集结束 force-stop 后任务消失。
 *
 * 窗口处理（2026-08-13 真机验证 + 2026-08-15 官方文档修正）：
 * - 启动窗口：背景全透明 + 图标全透明 PNG（动画期间内容不泄漏）；
 * - 页面：加载服务页 Index（任务快照=服务页，避免空白卡片点开全白屏）；
 * - loadContent 后延时 1.2s 等渲染完成再 moveAbilityToBackground()；
 *   采集 Ability 退后台后进程由 AUDIO_RECORDING 长时任务保活，native
 *   采集线程不受影响。
 * - 打开/退出动画不可隐藏（官方文档实证：moveWindowTo 对非自由窗口主窗口
 *   无效、setWindowTransitionAnimation 手机报 801），仅透明启动窗口缓解，
 *   勿以"无感"描述窗口动画。
 * - 服务页（Index）启动背景为白色（start_window_background_entry），
 *   避免透明背景导致的启动闪动。
 */
export default class EntryAbility extends UIAbility {
  /** 恢复音量目标值；<0 表示非恢复模式（正常采集/展示模式） */
  private restoreVolume: number = -1;
  /** 本次启动是否为采集模式（onCreate 按参数判定，onWindowStageCreate 用） */
  private captureMode: boolean = false;
  /** 窗口是否被移到屏幕外（采集模式渲染用）；恢复前台时移回屏幕 */
  private offScreen: boolean = false;
  /** 是否已退过后台（区分启动 foreground 与任务恢复 foreground） */
  private everBackgrounded: boolean = false;
  /** onWindowStageCreate 保存的窗口实例（onNewWant 单例复用切页面用） */
  private winStage: window.WindowStage | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onCreate, params: %{public}s', JSON.stringify(want.parameters));
    const rv = want.parameters?.['restoreVolume'];
    if (rv !== undefined && rv !== null) {
      // 恢复模式：不采集、不保活。音量恢复完成后在 onCreate 内直接自杀——
      // 不经过 onWindowStageCreate（窗口不创建），无打开/缩小动画（v1.0.10 实验，
      // 2026-08-15）。若自杀失败/被拒，onWindowStageCreate 恢复分支兜底自杀。
      const v = Number.parseInt(String(rv), 10);
      if (!Number.isNaN(v)) {
        this.restoreVolume = v;
        this.restoreAndDie(v);
      } else {
        hilog.error(DOMAIN, TAG, 'invalid restoreVolume: %{public}s', String(rv));
        this.terminateNow();
      }
      return;
    }
    // 采集模式（电脑端投屏拉起）：注册回调后启动采集（触发授权弹窗）
    this.captureMode = this.isCaptureMode(want);
    this.startCaptureFlow();
  }

  /**
   * 单例复用入口（Ability 已存活时 aa start / 点图标再次拉起）。
   * 按参数重新分派模式：采集模式把当前窗口切到透明页并退后台；
   * 展示模式（点图标）把窗口切回服务页。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onNewWant, params: %{public}s', JSON.stringify(want.parameters));
    const rv = want.parameters?.['restoreVolume'];
    if (rv !== undefined && rv !== null) {
      const v = Number.parseInt(String(rv), 10);
      if (!Number.isNaN(v)) {
        this.restoreVolume = v;
        this.restoreMediaVolume(v);
      }
      // 恢复模式（热启动）：音量已恢复，不重新 loadContent 直接自杀——
      // 缩小动画期间无新内容可显（removeMissionAfterTerminate 清任务卡片）
      this.terminateNow();
      return;
    }
    if (this.isCaptureMode(want)) {
      this.startCaptureFlow();
      this.loadBlank(false);
      return;
    }
    // 展示模式：窗口切回服务页（采集线程不受窗口切换影响）
    if (this.winStage !== null) {
      this.winStage.loadContent('pages/Index', (err: BusinessError) => {
        if (err.code) {
          hilog.error(DOMAIN, TAG, 'load Index failed: %{public}s', JSON.stringify(err));
        }
      });
      // 窗口若在屏幕外（上次采集模式移出的），移回屏幕内
      if (this.offScreen) {
        this.offScreen = false;
        try {
          this.winStage.getMainWindowSync().moveWindowTo(0, 0).catch((e: BusinessError) => {
            hilog.error(DOMAIN, TAG, 'moveWindowTo back failed: %{public}s', JSON.stringify(e));
          });
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'getMainWindow failed: %{public}s', JSON.stringify(e));
        }
      }
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.winStage = windowStage;
    if (this.restoreVolume >= 0) {
      // 恢复模式（冷启动兜底）：音量已在 onCreate 恢复，不加载任何内容直接自杀——
      // 窗口全程保持透明启动窗口（打开/缩小动画期间无内容可显，视觉"缩小到极致"），
      // 跳过 loadContent 让窗口存在时间最短；removeMissionAfterTerminate 清任务卡片
      this.terminateNow();
      return;
    }
    // 采集模式走透明页；展示模式（桌面图标点击）走服务页 Index
    if (this.captureMode) {
      this.loadBlank(false);
      return;
    }
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'load Index failed: %{public}s', JSON.stringify(err));
      }
    });
  }

  onWindowStageDestroy(): void {
    this.winStage = null;
    hilog.info(DOMAIN, TAG, 'onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'onForeground');
    // 任务恢复（曾退后台且窗口被移到屏幕外）时把窗口移回屏幕内，
    // 否则用户点最近任务卡片打开的是屏幕外的窗口（看似无反应）
    if (this.everBackgrounded && this.offScreen) {
      this.offScreen = false;
      try {
        const stage = this.winStage;
        if (stage !== null) {
          stage.getMainWindowSync().moveWindowTo(0, 0).catch((e: BusinessError) => {
            hilog.error(DOMAIN, TAG, 'moveWindowTo back failed: %{public}s', JSON.stringify(e));
          });
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'getMainWindow failed: %{public}s', JSON.stringify(e));
      }
    }
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'onBackground');
  }

  onDestroy(): void {
    // 停止采集（force-stop / 系统回收时触发；moveAbilityToBackground 不触发本方法）
    hilog.info(DOMAIN, TAG, 'onDestroy');
    audioCapture.stopCapture();
    this.stopContinuousTask();
  }

  /** 采集模式判断：电脑端 CMD_START_CAPTURE 带 --pb start true */
  private isCaptureMode(want: Want): boolean {
    return want.parameters?.['start'] === 'true' || want.parameters?.['start'] === true;
  }

  /** 采集流程：注册"已授权"回调（授权后静音）+ 语言码回调 + 启动采集 */
  private startCaptureFlow(): void {
    this.startContinuousTask();
    audioCapture.registerOnCaptureStarted(() => {
      this.muteDeviceVolume();
    });
    // 电脑端在音频链路建立后下发语言码（0=zh_CN 1=en_US 2=ja_JP 3=ko_KR）：
    // 保存到 Preferences，Index 页（用户手动打开）按电脑端语言设置显示文案。
    audioCapture.registerOnLanguage((lang: number) => {
      this.saveLanguage(lang);
    });
    const rc: number = audioCapture.startCapture();
    hilog.info(DOMAIN, TAG, 'startCapture rc=%{public}d', rc);
  }

  /**
   * 把主窗口移到屏幕外（打开/退出动画均在屏幕外播放）。
   * 多时机调用（loadBlank 提前/回调/自杀前），窗口未就绪时静默失败由后续时机兜底。
   * 官方限制（2026-08-15 文档实证，勿再依赖）：
   * - moveWindowTo："该方法对非自由窗口状态下的主窗口无效"（手机全屏=非自由窗口）；
   * - moveWindowToGlobal：非 FLOATING 悬浮窗口模式返回 1300010；
   * - setWindowTransitionAnimation：手机（非自由窗口）返回 801，仅 DESTROY 类型。
   * 结论：手机全屏模式下主窗口位置由系统托管，本方法实际无效（仅 2in1/平板等
   * 自由窗口设备可能生效，保留以兼容）。窗口动画不可隐藏，勿再以"无感"描述。
   */
  private tryMoveOffScreen(stage: window.WindowStage): void {
    let win: window.Window;
    try {
      win = stage.getMainWindowSync();
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'getMainWindow failed: %{public}s', JSON.stringify(err));
      return;
    }
    win.moveWindowTo(-2000, -2000).then(() => {
      this.offScreen = true;
    }).catch((e: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'moveWindowTo failed: %{public}s', JSON.stringify(e));
    });
  }

  /**
   * 恢复模式：等音量恢复完成后立即自杀（onCreate 内，窗口创建前）。
   * 窗口不创建 → 无打开/缩小动画（v1.0.10 实验路径）。
   */
  private async restoreAndDie(v: number): Promise<void> {
    await this.restoreMediaVolume(v);
    this.terminateNow();
  }

  /**
   * 立即自杀（恢复模式用）：不加载任何内容，窗口保持透明启动窗口，
   * 打开/缩小动画期间无内容可显；配合 removeMissionAfterTerminate 无任务卡片残留。
   * 冷启动路径（窗口未加载内容）动画全程透明；热启动路径（窗口已有服务页内容）
   * 动画显示既有内容（无法清空，已是最优）。
   */
  private terminateNow(): void {
    try {
      (this.context as common.UIAbilityContext).terminateSelf((e: BusinessError) => {
        if (e.code) {
          hilog.error(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(e));
        }
      });
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'terminateSelf threw: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 采集模式窗口：加载服务页 Index，退后台。
   * 背景（2026-08-15 官方文档实证修正）：
   * ① 系统在窗口退后台瞬间拍任务快照，窗口若未真正渲染过内容帧（立即退后台）
   *    则快照为空，最近任务卡片显示"白底+应用图标"占位——故加载 Index 并延时
   *    渲染后再退后台，快照=服务页；
   * ② 窗口打开/退出动画在手机上不可隐藏（moveWindowTo 对非自由窗口主窗口无效、
   *    setWindowTransitionAnimation 报 801——官方文档原文，见 tryMoveOffScreen
   *    注释），tryMoveOffScreen 仅对自由窗口设备（2in1/平板）可能生效；
   * ③ 恢复模式（实例存活走 onNewWant）不新开窗口，无打开/退出动画——正常
   *    结束投屏路径无感；兜底路径（实例已死新实例）动画必现，官方无解。
   */
  private loadBlank(terminateAfter: boolean): void {
    const stage = this.winStage;
    if (stage === null) {
      return;
    }
    // ① 窗口创建即移出屏幕：打开动画在屏幕外播放（窗口未就绪时失败，由 ②③ 兜底）
    this.tryMoveOffScreen(stage);
    stage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'load Index failed: %{public}s', JSON.stringify(err));
        return;
      }
      // ② 窗口已就绪，所有分支先确保在屏幕外再继续（打开动画残留部分在屏幕外播放）
      this.tryMoveOffScreen(stage);
      if (terminateAfter) {
        setTimeout(() => {
          // ③ 自杀前再确保屏幕外：退出（缩小）动画也在屏幕外播放
          this.tryMoveOffScreen(stage);
          (this.context as common.UIAbilityContext).terminateSelf((e: BusinessError) => {
            if (e.code) {
              hilog.error(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(e));
            }
          });
        }, 300);
        return;
      }
      // 等待 Index 在屏幕外完成渲染（约 1.2s），再退后台让系统拍快照
      setTimeout(() => {
        this.everBackgrounded = true;
        try {
          (this.context as common.UIAbilityContext).moveAbilityToBackground();
          hilog.info(DOMAIN, TAG, 'moved to background, capture continues (off-screen render)');
        } catch (e) {
          const err3 = e as BusinessError;
          hilog.error(DOMAIN, TAG, 'moveAbilityToBackground failed: %{public}s', JSON.stringify(err3));
        }
      }, 1200);
    });
  }

  /**
   * 静音：把媒体音量设为 0（系统音量 API，一次调用瞬时生效）。
   * 调用时机：用户点"允许"后（native 状态回调 STARTED 经 TSFN 触发本回调）。
   * 权限：ohos.permission.ACCESS_NOTIFICATION_POLICY（normal 级，安装时自动授予）。
   * 失败不阻断采集（电脑端有校验回退处理）。
   */
  private async muteDeviceVolume(): Promise<void> {
    try {
      const audioManager = audio.getAudioManager();
      const cur = await audioManager.getVolume(audio.AudioVolumeType.MEDIA);
      hilog.info(DOMAIN, TAG, 'mute: current media volume=%{public}d', cur);
      await audioManager.setVolume(audio.AudioVolumeType.MEDIA, 0);
      hilog.info(DOMAIN, TAG, 'mute ok (setVolume(0))');
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'mute failed: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 恢复音量：把媒体音量设为目标值（电脑端 stop() 时以 restoreVolume 参数拉起本应用）。
   * 失败仅记日志（电脑端有 uinput 按键回退）。
   */
  private async restoreMediaVolume(v: number): Promise<void> {
    try {
      const audioManager = audio.getAudioManager();
      await audioManager.setVolume(audio.AudioVolumeType.MEDIA, v);
      hilog.info(DOMAIN, TAG, 'restore volume to %{public}d ok', v);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'restore volume failed: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 保存电脑端下发的语言码（Index 页读取；无效值忽略）。
   * 文件 capture_cfg 与本 bundle 内页面共享。
   */
  private async saveLanguage(code: number): Promise<void> {
    if (code < 0 || code > 3) {
      return;
    }
    try {
      const pref = await preferences.getPreferences(this.context, 'capture_cfg');
      await pref.put('language', code);
      await pref.flush();
      hilog.info(DOMAIN, TAG, 'language saved: %{public}d', code);
      // 采集模式下窗口在屏幕外：重新加载页面让新语言立即生效（用户无感），
      // 否则页面加载时机早于语言码到达时显示旧语言，点开任务看到的语言不一致
      if (this.offScreen && this.winStage !== null) {
        this.winStage.loadContent('pages/Index', (err: BusinessError) => {
          if (err.code) {
            hilog.error(DOMAIN, TAG, 'reload Index failed: %{public}s', JSON.stringify(err));
          }
        });
      }
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'save language failed: %{public}s', JSON.stringify(err));
    }
  }

  /** 申请 AUDIO_RECORDING 后台长时任务：退后台后保活，避免进程冻结 */
  private async startContinuousTask(): Promise<void> {
    try {
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: 'com.hokit_jm.capture',
            abilityName: 'EntryAbility'
          }
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      };
      const wantAgentInstance = await wantAgent.getWantAgent(wantAgentInfo);
      await backgroundTaskManager.startBackgroundRunning(this.context,
        backgroundTaskManager.BackgroundMode.AUDIO_RECORDING, wantAgentInstance);
      hilog.info(DOMAIN, TAG, 'background task started');
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'background task start failed: %{public}s', JSON.stringify(e));
    }
  }

  private stopContinuousTask(): void {
    try {
      backgroundTaskManager.stopBackgroundRunning(this.context);
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'background task stop failed: %{public}s', JSON.stringify(e));
    }
  }
}

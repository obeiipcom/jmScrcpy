import { preferences } from '@kit.ArkData';
import { i18n } from '@kit.LocalizationKit';

/**
 * 服务信息页（用户手动点击手机桌面 jmScrcpy 图标打开）。
 *
 * 语言（v1.0.4，2026-08-14）：跟随电脑端「建木手机投屏」的语言设置——
 * 电脑端在音频链路建立后下发语言码（0=zh_CN 1=en_US 2=ja_JP 3=ko_KR），
 * 本页读取 Preferences 显示对应语言；从未投过屏（无语言码记录）时
 * 回退手机系统语言，再兜底中文。
 */

// 文案表（下标 0=zh_CN 1=en_US 2=ja_JP 3=ko_KR；ArkTS 不支持无类型对象字面量，用并行数组）
const APP_NAMES: string[] = [
  '建木投屏 · 音频采集服务',
  'JianMu Casting · Audio Capture Service',
  '建木投映 · 音声収集サービス',
  '건목 투영 · 오디오 수집 서비스'
];
const DESCS: string[] = [
  '本服务是「建木手机投屏」的配套组件，用于在投屏时采集手机声音并同步到电脑播放。',
  'This is a companion component of "JianMu Casting". It captures the phone\'s system audio during casting and plays it on the computer in sync.',
  'このサービスは「建木投映」の付属コンポーネントです。投映時にスマホの音声を収集し、パソコンと同期して再生します。',
  '이 서비스는 「건목 투영」의 보조 구성 요소로, 투영 중 휴대폰 소리를 수집하여 컴퓨터에서 동기화해 재생합니다.'
];
const ITEM1S: string[] = [
  '投屏时自动启动，无需手动打开',
  'Starts automatically when casting, no manual launch needed',
  '投映時に自動起動、手動で開く必要なし',
  '투영 시 자동 실행, 수동으로 열 필요 없음'
];
const ITEM2S: string[] = [
  '采集手机声音，与画面同步播放',
  'Captures phone audio and plays it in sync with the screen',
  'スマホの音声を収集し、画面と同期して再生',
  '휴대폰 소리를 수집하여 화면과 동기화해 재생'
];
const ITEM3S: string[] = [
  '投屏结束后自动恢复手机音量',
  'Restores phone volume automatically after casting',
  '投映終了後、スマホの音量を自動で復元',
  '투영 종료 후 휴대폰 볼륨 자동 복원'
];
const UNINSTALLS: string[] = [
  '如需卸载：设置 → 应用管理 → 建木投屏 · 音频采集服务',
  'To uninstall: Settings → Apps → JianMu Casting · Audio Capture Service',
  'アンインストール：設定 → アプリ管理 → 建木投映・音声収集サービス',
  '삭제 방법: 설정 → 앱 관리 → 건목 투영 · 오디오 수집 서비스'
];

@Entry
@Component
struct Index {
  @State appName: string = APP_NAMES[0];
  @State subtitle: string = 'jmScrcpy Audio Capture Service';
  @State desc: string = DESCS[0];
  @State item1: string = ITEM1S[0];
  @State item2: string = ITEM2S[0];
  @State item3: string = ITEM3S[0];
  @State uninstall: string = UNINSTALLS[0];
  @State version: string = 'v1.0.10';

  aboutToAppear(): void {
    this.loadLanguage();
  }

  /** 读取语言码：Preferences（电脑端投屏时下发）→ 手机系统语言 → 中文兜底 */
  async loadLanguage(): Promise<void> {
    let code = -1;
    try {
      const pref = await preferences.getPreferences(getContext(this), 'capture_cfg');
      code = pref.getSync('language', -1) as number;
    } catch (e) {
      code = -1;
    }
    if (code < 0 || code > 3) {
      code = this.systemLangCode();
    }
    this.applyTexts(code);
  }

  /** 手机系统语言 → 语言码（zh→0 en→1 ja→2 ko→3，其余兜底 0） */
  private systemLangCode(): number {
    let sys = '';
    try {
      sys = i18n.getSystemLanguage().toLowerCase();
    } catch (e) {
      sys = '';
    }
    if (sys.startsWith('en')) {
      return 1;
    }
    if (sys.startsWith('ja')) {
      return 2;
    }
    if (sys.startsWith('ko')) {
      return 3;
    }
    return 0;
  }

  private applyTexts(code: number): void {
    if (code < 0 || code > 3) {
      code = 0;
    }
    this.appName = APP_NAMES[code];
    this.desc = DESCS[code];
    this.item1 = ITEM1S[code];
    this.item2 = ITEM2S[code];
    this.item3 = ITEM3S[code];
    this.uninstall = UNINSTALLS[code];
  }

  build() {
    Column() {
      // 顶部：品牌图标 + 应用名
      Column() {
        Image($r('app.media.startIcon'))
          .width(88)
          .height(88)
          .borderRadius(20)
          .margin({ bottom: 14 })
        Text(this.appName)
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1E293B')
        Text(this.subtitle)
          .fontSize(12)
          .fontColor('#64748B')
          .margin({ top: 4 })
      }
      .margin({ top: 72, bottom: 28 })

      // 服务说明卡片
      Column() {
        Text(this.desc)
          .fontSize(14)
          .fontColor('#475569')
          .lineHeight(22)
          .textAlign(TextAlign.Start)
          .width('100%')
          .margin({ bottom: 14 })

        Row() {
          Text('✓')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#059669')
          Text(this.item1)
            .fontSize(14)
            .fontColor('#334155')
            .margin({ left: 8 })
        }
        .width('100%')
        .margin({ bottom: 10 })

        Row() {
          Text('✓')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#059669')
          Text(this.item2)
            .fontSize(14)
            .fontColor('#334155')
            .margin({ left: 8 })
        }
        .width('100%')
        .margin({ bottom: 10 })

        Row() {
          Text('✓')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#059669')
          Text(this.item3)
            .fontSize(14)
            .fontColor('#334155')
            .margin({ left: 8 })
        }
        .width('100%')
      }
      .padding(20)
      .backgroundColor('#F8FAFC')
      .borderRadius(16)
      .width('86%')

      // 底部提示
      Column() {
        Text(this.uninstall)
          .fontSize(12)
          .fontColor('#94A3B8')
          .textAlign(TextAlign.Center)
          .width('86%')
        Text(this.version)
          .fontSize(12)
          .fontColor('#CBD5E1')
          .margin({ top: 8 })
      }
      .margin({ top: 32 })

      Blank()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FFFFFF')
  }
}

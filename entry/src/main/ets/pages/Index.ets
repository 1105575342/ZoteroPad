import { uiMaterial } from '@kit.ArkUI';
import { createImmersiveGlass, NativeGlassModifier } from '../core/ui/MaterialEffects';

@Extend(Button)
function homeAction(primary: boolean) {
  .width('100%').height(50).borderRadius(999)
  .fontSize(17).fontWeight(FontWeight.Medium)
  .backgroundColor(primary ? '#1F2024' : '#CCFFFFFF')
  .fontColor(primary ? '#FFFFFF' : '#1F2024')
  .border({ width: 1, color: primary ? '#1F2024' : '#D9FFFFFF' })
}

@Entry
@Component
struct Index {
  private readonly glass: NativeGlassModifier = new NativeGlassModifier(
    createImmersiveGlass(uiMaterial.ImmersiveStyle.THIN, '#80FFFCF6', '#CCFFFFFF', true, false),
    '#BFFFFFFF', BlurStyle.COMPONENT_REGULAR);
  @State message: string = '';

  private async navigate(url: string): Promise<void> {
    this.message = '';
    try {
      await this.getUIContext().getRouter().pushUrl({ url: url });
    } catch {
      this.message = '页面打开失败，请重试。';
    }
  }

  build(): void {
    Stack() {
      Column() {}
        .width('100%').height('100%')
        .radialGradient({
          center: ['14%', '10%'],
          radius: '52%',
          colors: [['#CCFFFEFA', 0.0], ['#00FFFEFA', 1.0]]
        })
        .hitTestBehavior(HitTestMode.None)
      Column() {}
        .width('100%').height('100%')
        .radialGradient({
          center: ['88%', '90%'],
          radius: '56%',
          colors: [['#58F3DFC0', 0.0], ['#00F3DFC0', 1.0]]
        })
        .hitTestBehavior(HitTestMode.None)
      Scroll() {
        Column({ space: 12 }) {
          Column({ space: 10 }) {
            Text('ZoteroPad')
              .fontSize(40)
              .fontWeight(FontWeight.Bold)
              .fontColor('#1F2024')
            Text('浏览文献，阅读 PDF，手写批注')
              .fontSize(16)
              .fontColor('#65655F')
          }
          .margin({ bottom: 24 })

          Button('进入文献库')
            .homeAction(true)
            .onClick((): void => { void this.navigate('pages/LibraryPage'); })
          Button('账号设置')
            .homeAction(false)
            .onClick((): void => { void this.navigate('pages/SettingsPage'); })
          if (this.message) {
            Text(this.message).fontColor('#883D38')
          }
          Button('笔事件探测页')
            .homeAction(false).margin({ top: 12 }).height(44).fontSize(14).fontColor('#65655F')
            .onClick((): void => { void this.navigate('pages/ProbeStylusPage'); })
        }
        .width('100%').constraintSize({ maxWidth: 420 })
        .padding({ top: 42, bottom: 24, left: 28, right: 28 })
        .attributeModifier(this.glass).borderRadius(24)
        .shadow({ radius: 28, offsetY: 10, color: '#1654422D' })
        .border({ width: 1, color: '#D9FFFFFF' })
      }
      .width('100%').height('100%').padding(20)
      .align(Alignment.Center)
    }
    .width('100%').height('100%').clip(true)
    .linearGradient({ angle: 145, colors: [['#F4F2EE', 0], ['#ECEEF2', 1]] })
  }
}

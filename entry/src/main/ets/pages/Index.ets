@Entry
@Component
struct Index {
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
    Column({ space: 16 }) {
      Column({ space: 8 }) {
        Text('ZoteroPad')
          .fontSize(38)
          .fontWeight(FontWeight.Bold)
          .fontColor('#142C43')
        Text('浏览文献，阅读 PDF，手写批注')
          .fontSize(16)
          .fontColor('#516578')
      }
      .margin({ bottom: 16 })

      Button('进入文献库')
        .width('100%')
        .height(50)
        .backgroundColor('#146762')
        .onClick((): void => { void this.navigate('pages/LibraryPage'); })
      Button('账号设置')
        .width('100%')
        .height(50)
        .backgroundColor('#E2EDEE')
        .fontColor('#145754')
        .onClick((): void => { void this.navigate('pages/SettingsPage'); })
      Button('Phase 0 笔事件探测页')
        .fontColor('#516578')
        .backgroundColor(Color.Transparent)
        .onClick((): void => { void this.navigate('pages/ProbeStylusPage'); })
      if (this.message) {
        Text(this.message).fontColor('#AA3131')
      }
    }
    .constraintSize({ maxWidth: 440 })
    .width('100%')
    .height('100%')
    .padding(24)
    .justifyContent(FlexAlign.Center)
  }
}

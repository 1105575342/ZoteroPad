@Entry
@Component
struct Index {
  build() {
    Column({ space: 16 }) {
      Text('ZoteroPad')
        .fontSize(28)
        .fontWeight(FontWeight.Bold)
      Text('Phase 0 可行性验证工作台')
        .fontSize(15)
        .fontColor('#666666')
      Button('进入真机笔事件与 PDF Kit 探测页 (T0.2)')
        .width(340)
        .height(48)
        .onClick(() => {
          void this.getUIContext().getRouter().pushUrl({ url: 'pages/ProbeStylusPage' });
        })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}

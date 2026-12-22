import { promptAction, uiMaterial } from '@kit.ArkUI';
import { createImmersiveGlass, NativeGlassModifier } from '../core/ui/MaterialEffects';
import { common } from '@kit.AbilityKit';
import { AppServices, describeSync, isWriteAllowed, OAuthAppConfig, OAuthLoginParams } from '../core/AppServices';
import { ZoteroLibraryType } from '../core/model/ZoteroModels';
import { ZoteroKeyIdentity } from '../core/network/ZoteroApiClient';
import { OAUTH_CALLBACK } from '../core/network/ZoteroOAuthClient';
import { AccountConfig, libraryKey } from '../core/storage/AccountConfigStore';

@Extend(Button)
function settingsAction(primary: boolean) {
  .height(46).borderRadius(999).fontSize(15).fontWeight(FontWeight.Medium)
  .backgroundColor(primary ? '#1F2024' : '#CCFFFFFF')
  .fontColor(primary ? '#FFFFFF' : '#1F2024')
  .border({ width: 1, color: primary ? '#1F2024' : '#D9FFFFFF' })
}

@Extend(TextInput)
function settingsField() {
  .height(48).borderRadius(999).backgroundColor('#BFFFFFFF')
  .border({ width: 1, color: '#D9FFFFFF' })
  .fontColor('#1F2024').placeholderColor('#65655F').caretColor('#1F2024')
  .selectedBackgroundColor('#26242421')
}

@Extend(Column)
function settingsCard(material: NativeGlassModifier) {
  .alignItems(HorizontalAlign.Start).width('100%').padding(20)
  .attributeModifier(material).borderRadius(24).border({ width: 1, color: '#D9FFFFFF' })
  .shadow({ radius: 18, offsetY: 6, color: '#1254422D' })
}

@Entry
@Component
struct SettingsPage {
  private readonly glass: NativeGlassModifier = new NativeGlassModifier(
    createImmersiveGlass(uiMaterial.ImmersiveStyle.THIN, '#80FFFCF6', '#CCFFFFFF', true, false),
    '#BFFFFFFF', BlurStyle.COMPONENT_REGULAR);
  private pageAlive: boolean = false;
  private loadGeneration: number = 0;
  private refreshOnReturn: boolean = false;
  private clientKey: string = '';
  private clientSecret: string = '';
  @State private configured: boolean = false;
  @State private editingConfig: boolean = false;
  @State private writeAccess: boolean = false;
  @State private manual: boolean = false;
  private apiKey: string = '';
  private keyInput: TextInputController = new TextInputController();
  @State private libraryType: ZoteroLibraryType = 'users';
  @State private groupId: string = '';
  @State private testOnly: boolean = true;
  @State private account: AccountConfig | undefined = undefined;
  @State private busy: boolean = true;
  @State private message: string = '正在读取账号…';

  onPageShow(): void {
    if (!this.pageAlive || this.refreshOnReturn) {
      this.pageAlive = true;
      this.refreshOnReturn = false;
      void this.loadAccount();
    }
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
    this.apiKey = '';
    this.clearConfigInput();
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  onBackPress(): boolean {
    return this.busy;
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private services(): Promise<AppServices> {
    return AppServices.getInstance(this.context());
  }

  private async loadAccount(): Promise<void> {
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    try {
      const services: AppServices = await this.services();
      const saved: AccountConfig | undefined = await services.accountStore.load();
      if (!this.isCurrent(generation)) {
        return;
      }
      this.account = saved;
      if (saved) {
        this.libraryType = saved.libraryType;
        this.groupId = saved.libraryType === 'groups' ? saved.libraryId : '';
        this.testOnly = saved.isTestLibraryOnly;
      }
      const config: OAuthAppConfig | undefined = await services.loadOAuthAppConfig(this.context());
      if (!this.isCurrent(generation)) {
        return;
      }
      this.configured = config !== undefined;
      this.editingConfig = !this.configured;
      this.message = '';
    } catch {
      if (this.isCurrent(generation)) {
        this.configured = false;
        this.editingConfig = true;
        this.message = '读取账号或 OAuth 配置失败，请检查设备解锁状态后重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private clearConfigInput(): void {
    this.clientKey = '';
    this.clientSecret = '';
  }

  private async saveConfig(): Promise<void> {
    if (!this.pageAlive || this.busy) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    try {
      const services: AppServices = await this.services();
      if (!this.isCurrent(generation)) {
        return;
      }
      await services.saveOAuthAppConfig(this.clientKey, this.clientSecret);
      if (this.isCurrent(generation)) {
        this.clearConfigInput();
        this.configured = true;
        this.editingConfig = false;
        this.message = '应用配置已保存，可以登录 Zotero。';
      }
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '保存失败，请填写有效的 Client Key 和 Client Secret，并确认设备已解锁。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async login(): Promise<void> {
    if (!this.pageAlive || this.busy || !this.configured || this.editingConfig) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.manual = false;
    this.apiKey = '';
    this.refreshOnReturn = true;
    try {
      const params: OAuthLoginParams = { writeAccess: this.writeAccess };
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/OAuthLoginPage', params: params });
    } catch {
      if (this.isCurrent(generation)) {
        this.refreshOnReturn = false;
        this.message = '无法打开登录页，请重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async verifyAndSave(): Promise<void> {
    if (!this.pageAlive || this.busy) {
      return;
    }
    const key: string = this.apiKey.trim();
    const id: string = this.groupId.trim();
    if (!key) {
      this.message = '请输入 Zotero API Key。';
      return;
    }
    if (this.libraryType === 'groups' && !/^[1-9][0-9]*$/.test(id)) {
      this.message = '请输入有效的群组 ID。';
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.apiKey = '';
    this.keyInput.deleteText();
    this.message = '正在验证 API Key…';
    let validated: boolean = false;
    try {
      const services: AppServices = await this.services();
      if (!this.isCurrent(generation)) {
        return;
      }
      const identity: ZoteroKeyIdentity = await services.apiClient.validateApiKey(key);
      if (!this.isCurrent(generation)) {
        return;
      }
      validated = true;
      const config: AccountConfig = {
        libraryType: this.libraryType,
        libraryId: this.libraryType === 'users' ? String(identity.userID) : id,
        username: identity.username,
        isTestLibraryOnly: this.testOnly
      };
      const target: string = (config.libraryType === 'users' ? '个人库 ' : '群组库 ') + config.libraryId;
      const confirmed: boolean = await this.confirmTarget(target, config.isTestLibraryOnly);
      if (!this.isCurrent(generation)) {
        return;
      }
      if (!confirmed) {
        this.message = '已取消，账号设置未变更。';
        return;
      }
      if (config.isTestLibraryOnly) {
        config.approvedTestLibraryKey = libraryKey(config);
      }
      services.assertWriteAllowed(config);
      await services.saveAccount(config, key);
      if (this.isCurrent(generation)) {
        this.account = config;
        this.manual = false;
        this.message = '账号已保存。可先仅拉取云端文献，检查访问权限。';
      }
    } catch {
      if (this.isCurrent(generation)) {
        this.message = validated ? '保存失败，请重新验证并保存。' : '验证失败，请检查 API Key 和网络连接。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async confirmTarget(target: string, testOnly: boolean): Promise<boolean> {
    try {
      const response: promptAction.ShowDialogSuccessResponse = await this.getUIContext().getPromptAction().showDialog({
        title: testOnly ? '确认测试库' : '关闭测试库限制',
        message: testOnly ? '请确认' + target + '是测试库。同步会向该库写入条目、附件和批注。' :
          '关闭后将允许向' + target + '写入条目、附件和批注。请勿使用主文献库调试。',
        buttons: [
          { text: '取消', color: '#65655F' },
          { text: testOnly ? '确认是测试库' : '关闭限制并保存', color: testOnly ? '#1F2024' : '#883D38' }
        ]
      });
      return response.index === 1;
    } catch {
      return false;
    }
  }

  private canWrite(): boolean {
    const saved: AccountConfig | undefined = this.account;
    return saved !== undefined && isWriteAllowed(saved);
  }

  private async sync(pullOnly: boolean): Promise<void> {
    const saved: AccountConfig | undefined = this.account;
    if (!this.pageAlive || this.busy || !saved) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.message = pullOnly ? '正在拉取云端文献…' : '正在双向同步…';
    try {
      const services: AppServices = await this.services();
      if (!this.isCurrent(generation)) {
        return;
      }
      const result: string = describeSync(pullOnly ? await services.pullOnly(saved) : await services.sync(saved));
      if (this.isCurrent(generation)) {
        this.message = result;
      }
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '同步未启动，请检查账号凭据后重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async signOut(): Promise<void> {
    if (!this.pageAlive || this.busy) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.apiKey = '';
    this.manual = false;
    this.writeAccess = false;
    try {
      const services: AppServices = await this.services();
      if (!this.isCurrent(generation)) {
        return;
      }
      await services.clearAccount();
      if (!this.isCurrent(generation)) {
        return;
      }
      this.account = undefined;
      this.libraryType = 'users';
      this.groupId = '';
      this.testOnly = true;
      this.message = '凭据已清除，本机文献和批注已保留。';
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '未能完整清除账号和凭据，请重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  @Builder
  private oauthForm(): void {
    Text('Zotero 登录').fontSize(20).fontWeight(FontWeight.Bold).fontColor('#1F2024')
    Text('OAuth 1.0a 授权范围').fontSize(14).fontColor('#65655F')
    Row({ space: 10 }) {
      Button('仅只读拉取', { type: ButtonType.Capsule })
        .layoutWeight(1).settingsAction(!this.writeAccess)
        .onClick((): void => { this.writeAccess = false; })
      Button('读写', { type: ButtonType.Capsule })
        .layoutWeight(1).settingsAction(this.writeAccess)
        .onClick((): void => { this.writeAccess = true; })
    }
    .width('100%')
    Text(this.writeAccess ? '申请个人库、笔记和所有群组的读写权限。登录后需确认个人库写入。' :
      '申请个人库、笔记和所有群组的读取权限。登录后仅拉取个人库，不上传本机改动。')
      .fontSize(14).fontColor(this.writeAccess ? '#805219' : '#65655F')
    if (this.editingConfig) {
      Divider().color('#E4E4DE')
      Text('配置 OAuth 应用').fontColor('#1F2024').fontWeight(FontWeight.Medium)
      Text('在 https://www.zotero.org/oauth/apps 注册应用，回调地址填写 ' + OAUTH_CALLBACK)
        .fontSize(14).fontColor('#52524D').copyOption(CopyOptions.InApp)
      TextInput({ placeholder: 'Client Key' }).settingsField().enableAutoFill(false)
        .onChange((value: string): void => { this.clientKey = value; })
      TextInput({ placeholder: 'Client Secret' }).settingsField()
        .type(InputType.Password).enableAutoFill(false).showPasswordIcon(false)
        .onChange((value: string): void => { this.clientSecret = value; })
      Button('保存应用配置', { type: ButtonType.Capsule }).width('100%').settingsAction(true)
        .onClick((): void => { void this.saveConfig(); })
    }
    Button('使用 Zotero 账号登录（OAuth）', { type: ButtonType.Capsule })
      .width('100%').settingsAction(true)
      .enabled(this.configured && !this.editingConfig)
      .onClick((): void => { void this.login(); })
    if (this.configured) {
      Button(this.editingConfig ? '取消修改' : '修改 OAuth 应用配置', { type: ButtonType.Capsule })
        .width('100%').settingsAction(false)
        .onClick((): void => {
          this.clearConfigInput();
          this.editingConfig = !this.editingConfig;
        })
    }
  }

  @Builder
  private manualForm(): void {
    TextInput({ controller: this.keyInput, placeholder: 'Zotero API Key' }).settingsField()
      .type(InputType.Password)
      .enableAutoFill(false)
      .showPasswordIcon(false)
      .onChange((value: string): void => { this.apiKey = value; })
    Row({ space: 10 }) {
      Button('个人库', { type: ButtonType.Capsule })
        .layoutWeight(1).settingsAction(this.libraryType === 'users')
        .onClick((): void => { this.libraryType = 'users'; })
      Button('群组库', { type: ButtonType.Capsule })
        .layoutWeight(1).settingsAction(this.libraryType === 'groups')
        .onClick((): void => { this.libraryType = 'groups'; })
    }
    .width('100%')
    if (this.libraryType === 'groups') {
      TextInput({ text: this.groupId, placeholder: '群组 ID' }).settingsField()
        .type(InputType.Number)
        .onChange((value: string): void => { this.groupId = value; })
    } else {
      Text('验证后自动使用该账号的用户 ID。').fontSize(14).fontColor('#65655F')
    }
    Row({ space: 12 }) {
      Text('仅允许写入已确认的测试库').fontColor('#1F2024').layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.testOnly }).selectedColor('#1F2024')
        .onChange((enabled: boolean): void => { this.testOnly = enabled; })
    }
    .width('100%')
    Text(this.testOnly ? '验证后请核对库 ID 并确认。同步使用已保存的账号和设置。' :
      '关闭限制后可写入非测试库。请勿使用主文献库调试。')
      .fontSize(14).fontColor('#805219')
    Button('验证并保存', { type: ButtonType.Capsule })
      .width('100%').settingsAction(true)
      .onClick((): void => { void this.verifyAndSave(); })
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
        Column({ space: 16 }) {
          Row({ space: 12 }) {
            Button('返回', { type: ButtonType.Capsule }).settingsAction(false).onClick((): void => { this.getUIContext().getRouter().back(); })
            Text('账号设置').fontColor('#1F2024').fontSize(26).fontWeight(FontWeight.Bold)
          }
          .width('100%')
          Column({ space: 12 }) {
            Text('当前账号与同步').fontSize(20).fontWeight(FontWeight.Bold).fontColor('#1F2024')
            if (this.account !== undefined) {
              Text(`${this.account.username}  ·  ${this.account.libraryType === 'users' ? '个人库' : '群组库'} ${this.account.libraryId}`)
                .fontWeight(FontWeight.Medium).fontColor('#1F2024')
              Text(!this.canWrite() ? '当前库仅允许拉取。若需双向同步，请重新选择读写授权。' :
                this.account.isTestLibraryOnly ? '当前库已确认为测试库' : '当前库已允许读写，未启用测试库限制。')
                .fontSize(14).fontColor('#805219')
            } else {
              Text('尚未登录').fontColor('#65655F')
            }
            if (this.message) {
              Text(this.message).fontSize(15).fontColor('#52524D')
            }
            if (this.account !== undefined) {
              Button('仅拉取云端文献（安全只读）', { type: ButtonType.Capsule })
                .width('100%').settingsAction(true)
                .onClick((): void => { void this.sync(true); })
              Button('完整双向同步', { type: ButtonType.Capsule })
                .width('100%').settingsAction(false).enabled(this.canWrite())
                .onClick((): void => { void this.sync(false); })
              Divider().color('#E4E4DE')
              Button('退出登录/清除凭据', { type: ButtonType.Capsule })
                .settingsAction(false).width('100%').fontColor('#883D38')
                .onClick((): void => { void this.signOut(); })
            }
          }
          .settingsCard(this.glass)

          Column({ space: 14 }) {
            this.oauthForm()
          }
          .settingsCard(this.glass)

          Column({ space: 14 }) {
            Button(this.manual ? '收起手动登录' : '手动 API Key 登录', { type: ButtonType.Capsule })
              .width('100%').settingsAction(false)
              .onClick((): void => {
                this.apiKey = '';
                this.manual = !this.manual;
              })
            if (this.manual) {
              this.manualForm()
            }
          }
          .settingsCard(this.glass)
        }
        .enabled(!this.busy)
        .alignItems(HorizontalAlign.Start)
        .width('100%').constraintSize({ maxWidth: 720 })
        .padding({ top: 24, bottom: 36 })
      }
      .width('100%').height('100%').padding({ left: 16, right: 16 })
      .align(Alignment.Top)
    }
    .width('100%').height('100%').clip(true)
    .linearGradient({ angle: 145, colors: [['#F4F2EE', 0], ['#ECEEF2', 1]] })
  }
}

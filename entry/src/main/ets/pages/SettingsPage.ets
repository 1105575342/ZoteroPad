import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { AppServices, describeSync, isWriteAllowed, OAuthAppConfig, OAuthLoginParams } from '../core/AppServices';
import { ZoteroLibraryType } from '../core/model/ZoteroModels';
import { ZoteroKeyIdentity } from '../core/network/ZoteroApiClient';
import { OAUTH_CALLBACK } from '../core/network/ZoteroOAuthClient';
import { AccountConfig, libraryKey } from '../core/storage/AccountConfigStore';

@Entry
@Component
struct SettingsPage {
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
          { text: '取消', color: '#516578' },
          { text: testOnly ? '确认是测试库' : '关闭限制并保存', color: testOnly ? '#146762' : '#A52B2B' }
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
    Text('授权范围').fontSize(17).fontWeight(FontWeight.Medium)
    Row({ space: 10 }) {
      Button('仅只读拉取')
        .backgroundColor(this.writeAccess ? '#647687' : '#146762')
        .onClick((): void => { this.writeAccess = false; })
      Button('读写')
        .backgroundColor(this.writeAccess ? '#146762' : '#647687')
        .onClick((): void => { this.writeAccess = true; })
    }
    Text(this.writeAccess ? '申请个人库、笔记和所有群组的读写权限。登录后需确认个人库写入。' :
      '申请个人库、笔记和所有群组的读取权限。登录后仅拉取个人库，不上传本机改动。')
      .fontSize(14).fontColor(this.writeAccess ? '#805219' : '#516578')
    if (this.editingConfig) {
      Text('配置 OAuth 应用').fontWeight(FontWeight.Medium)
      Text('在 https://www.zotero.org/oauth/apps 注册应用，回调地址填写 ' + OAUTH_CALLBACK)
        .fontSize(14).fontColor('#315670').copyOption(CopyOptions.InApp)
      TextInput({ placeholder: 'Client Key' }).enableAutoFill(false)
        .onChange((value: string): void => { this.clientKey = value; })
      TextInput({ placeholder: 'Client Secret' })
        .type(InputType.Password).enableAutoFill(false).showPasswordIcon(false)
        .onChange((value: string): void => { this.clientSecret = value; })
      Button('保存应用配置').width('100%').backgroundColor('#146762')
        .onClick((): void => { void this.saveConfig(); })
    }
    Button('使用 Zotero 账号登录（OAuth）')
      .width('100%').height(46).backgroundColor('#146762')
      .enabled(this.configured && !this.editingConfig)
      .onClick((): void => { void this.login(); })
    if (this.configured) {
      Button(this.editingConfig ? '取消修改' : '修改 OAuth 应用配置')
        .backgroundColor('#EDF2F6').fontColor('#315670')
        .onClick((): void => {
          this.clearConfigInput();
          this.editingConfig = !this.editingConfig;
        })
    }
  }

  @Builder
  private manualForm(): void {
    TextInput({ controller: this.keyInput, placeholder: 'Zotero API Key' })
      .type(InputType.Password)
      .enableAutoFill(false)
      .showPasswordIcon(false)
      .onChange((value: string): void => { this.apiKey = value; })
    Row({ space: 10 }) {
      Button('个人库')
        .backgroundColor(this.libraryType === 'users' ? '#146762' : '#647687')
        .onClick((): void => { this.libraryType = 'users'; })
      Button('群组库')
        .backgroundColor(this.libraryType === 'groups' ? '#146762' : '#647687')
        .onClick((): void => { this.libraryType = 'groups'; })
    }
    if (this.libraryType === 'groups') {
      TextInput({ text: this.groupId, placeholder: '群组 ID' })
        .type(InputType.Number)
        .onChange((value: string): void => { this.groupId = value; })
    } else {
      Text('验证后自动使用该账号的用户 ID。').fontSize(14).fontColor('#516578')
    }
    Row({ space: 12 }) {
      Text('仅允许写入已确认的测试库').layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.testOnly })
        .onChange((enabled: boolean): void => { this.testOnly = enabled; })
    }
    .width('100%')
    Text(this.testOnly ? '验证后请核对库 ID 并确认。同步使用已保存的账号和设置。' :
      '关闭限制后可写入非测试库。请勿使用主文献库调试。')
      .fontSize(14).fontColor('#805219')
    Button('验证并保存')
      .width('100%').height(46).backgroundColor('#146762')
      .onClick((): void => { void this.verifyAndSave(); })
  }

  build(): void {
    Scroll() {
      Column({ space: 16 }) {
        Row({ space: 12 }) {
          Button('返回').onClick((): void => { this.getUIContext().getRouter().back(); })
          Text('账号设置').fontSize(26).fontWeight(FontWeight.Bold)
        }
        .width('100%')
        if (this.account !== undefined) {
          Text(`当前账号  ${this.account.username}  ·  ${this.account.libraryType === 'users' ? '个人库' : '群组库'} ${this.account.libraryId}`)
            .fontWeight(FontWeight.Medium)
          Text(!this.canWrite() ? '当前库仅允许拉取。若需双向同步，请重新选择读写授权。' :
            this.account.isTestLibraryOnly ? '当前库已确认为测试库' : '当前库已允许读写，未启用测试库限制。')
            .fontSize(14).fontColor('#805219')
        } else {
          Text('尚未登录').fontColor('#516578')
        }
        if (this.message) {
          Text(this.message).fontSize(15).fontColor('#315670')
        }
        if (this.account !== undefined) {
          Button('仅拉取云端文献（安全只读）')
            .width('100%').height(46).backgroundColor('#146762')
            .onClick((): void => { void this.sync(true); })
          Button('完整双向同步')
            .width('100%').enabled(this.canWrite())
            .onClick((): void => { void this.sync(false); })
          Button('退出登录/清除凭据')
            .backgroundColor('#FBEAEA').fontColor('#A52B2B')
            .onClick((): void => { void this.signOut(); })
          Divider()
        }
        this.oauthForm()
        Divider()
        Button(this.manual ? '收起手动登录' : '手动 API Key 登录')
          .backgroundColor('#EDF2F6').fontColor('#315670')
          .onClick((): void => {
            this.apiKey = '';
            this.manual = !this.manual;
          })
        if (this.manual) {
          this.manualForm()
        }
      }
      .enabled(!this.busy)
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: 600 })
      .width('100%')
      .padding(24)
    }
    .width('100%')
    .height('100%')
  }
}

import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { AppServices, OAuthAppConfig, OAuthLoginParams } from '../core/AppServices';
import {
  callbackVerifier, OAUTH_CALLBACK, ZoteroAccessToken, ZoteroOAuthClient, ZoteroTemporaryToken
} from '../core/network/ZoteroOAuthClient';
import { AccountConfig } from '../core/storage/AccountConfigStore';

@Entry
@Component
struct OAuthLoginPage {
  private controller: webview.WebviewController = new webview.WebviewController();
  private client: ZoteroOAuthClient = new ZoteroOAuthClient();
  private pageAlive: boolean = false;
  private generation: number = 0;
  private writeAccess: boolean = false;
  private config: OAuthAppConfig | undefined = undefined;
  private temporary: ZoteroTemporaryToken | undefined = undefined;
  @State private authorizeUrl: string = '';
  @State private message: string = '正在连接 Zotero…';
  @State private saving: boolean = false;

  aboutToAppear(): void {
    this.pageAlive = true;
    void this.begin(++this.generation);
  }

  aboutToDisappear(): void {
    this.invalidate();
  }

  onPageHide(): void {
    this.invalidate();
  }

  onBackPress(): boolean {
    if (!this.saving) {
      this.invalidate();
    }
    return this.saving;
  }

  private invalidate(): void {
    this.pageAlive = false;
    this.generation++;
    this.authorizeUrl = '';
    this.clearSession();
  }

  private clearSession(): void {
    this.config = undefined;
    this.temporary = undefined;
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && this.generation === generation;
  }

  private async begin(generation: number): Promise<void> {
    try {
      const params: OAuthLoginParams = this.getUIContext().getRouter().getParams() as OAuthLoginParams;
      this.writeAccess = params?.writeAccess === true;
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const services: AppServices = await AppServices.getInstance(context);
      if (!this.isCurrent(generation)) {
        return;
      }
      const config: OAuthAppConfig | undefined = await services.loadOAuthAppConfig(context);
      if (!this.isCurrent(generation)) {
        return;
      }
      if (!config) {
        this.message = '请返回账号设置，先配置 OAuth 应用。';
        return;
      }
      const token: ZoteroTemporaryToken = await this.client.requestTemporaryToken(config.clientKey, config.clientSecret);
      if (!this.isCurrent(generation)) {
        return;
      }
      this.config = config;
      this.temporary = token;
      this.authorizeUrl = this.client.buildAuthorizeUrl(token.oauthToken, this.writeAccess);
      this.message = this.writeAccess ? '请核对个人库和群组的读写权限' : '请核对个人库和群组的只读权限';
    } catch {
      if (this.isCurrent(generation)) {
        this.clearSession();
        this.message = '无法发起授权，请返回检查应用配置、回调地址和网络。';
      }
    }
  }

  private intercept(event: OnLoadInterceptEvent): boolean {
    if (!this.pageAlive) {
      return true;
    }
    const url: string = event.data.getRequestUrl();
    if (!url.startsWith(OAUTH_CALLBACK)) {
      return event.data.isMainFrame() && !/^https:\/\/([a-z0-9-]+\.)*zotero\.org\//i.test(url);
    }
    const token: ZoteroTemporaryToken | undefined = this.temporary;
    const config: OAuthAppConfig | undefined = this.config;
    if (!event.data.isMainFrame() || !token || !config) {
      return true;
    }
    const verifier: string = callbackVerifier(url, token.oauthToken);
    if (!verifier.trim()) {
      if (url.indexOf('denied=') >= 0 || url.indexOf('error=') >= 0) {
        this.clearSession();
        this.authorizeUrl = '';
        this.message = '授权已取消，请返回重新登录。';
      }
      return true;
    }
    // Consume the session synchronously only after strict callback verification.
    this.clearSession();
    this.authorizeUrl = '';
    this.message = '正在验证授权与权限范围…';
    const exchange: Promise<ZoteroAccessToken> = this.client.exchangeAccessToken(config.clientKey,
      config.clientSecret, token.oauthToken, token.oauthTokenSecret, verifier);
    void this.finish(exchange, ++this.generation);
    return true;
  }

  private async confirmWrite(account: AccountConfig): Promise<boolean> {
    try {
      const response: promptAction.ShowDialogSuccessResponse = await this.getUIContext().getPromptAction().showDialog({
        title: '允许双向同步？',
        message: account.username + ' 的个人库 ' + account.libraryId +
          ' 将关闭测试库限制。完整同步会上传本机待同步的条目、附件和批注。',
        buttons: [{ text: '取消', color: '#516578' }, { text: '确认读写', color: '#A52B2B' }]
      });
      return response.index === 1;
    } catch {
      return false;
    }
  }

  private async finish(exchange: Promise<ZoteroAccessToken>, generation: number): Promise<void> {
    try {
      const access: ZoteroAccessToken = await exchange;
      if (!this.isCurrent(generation)) {
        return;
      }
      await this.client.verifyKeyAccess(access.apiKey, access.userID, !this.writeAccess);
      if (!this.isCurrent(generation)) {
        return;
      }
      // Read-only accounts deliberately have no approvedTestLibraryKey.
      const account: AccountConfig = {
        libraryType: 'users',
        libraryId: String(access.userID),
        username: access.username,
        isTestLibraryOnly: !this.writeAccess
      };
      if (this.writeAccess) {
        const confirmed: boolean = await this.confirmWrite(account);
        if (!this.isCurrent(generation)) {
          return;
        }
        if (!confirmed) {
          this.message = '已取消保存，本机账号未变更。';
          return;
        }
      }
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const services: AppServices = await AppServices.getInstance(context);
      if (!this.isCurrent(generation)) {
        return;
      }
      this.saving = true;
      this.message = '正在保存账号…';
      await services.saveAccount(account, access.apiKey);
      if (this.isCurrent(generation)) {
        this.saving = false;
        this.getUIContext().getRouter().back();
      }
    } catch (err) {
      if (this.isCurrent(generation)) {
        this.saving = false;
        this.message = err instanceof Error && err.message.indexOf('写权限') >= 0
          ? err.message
          : '登录或保存失败，请返回重新授权。';
      }
    }
  }

  build(): void {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Button('返回').enabled(!this.saving).onClick((): void => {
          this.invalidate();
          this.getUIContext().getRouter().back();
        })
        Text('Zotero 账号登录').fontSize(22).fontWeight(FontWeight.Bold)
      }
      .width('100%').padding({ left: 16, right: 16, top: 16 })
      Text(this.message).fontSize(15).fontColor('#315670').padding({ left: 16, right: 16 })
      if (this.authorizeUrl.length > 0) {
        Web({ src: this.authorizeUrl, controller: this.controller, incognitoMode: true })
          .width('100%').layoutWeight(1)
          .fileAccess(false)
          .mixedMode(MixedMode.None)
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .onLoadIntercept((event: OnLoadInterceptEvent): boolean => this.intercept(event))
          .onRenderExited((): void => {
            if (this.pageAlive) {
              this.invalidate();
              this.message = '授权页面渲染进程异常退出，请返回重试。';
            }
          })
          .onErrorReceive((event: OnErrorReceiveEvent): void => {
            if (this.pageAlive && this.temporary && event.request.isMainFrame() &&
              !event.request.getRequestUrl().startsWith(OAUTH_CALLBACK)) {
              this.clearSession();
              this.authorizeUrl = '';
              this.message = '授权页面加载失败，请返回检查网络后重试。';
            }
          })
      }
    }
    .width('100%').height('100%')
  }
}

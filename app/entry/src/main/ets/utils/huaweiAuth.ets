/**
 * 商店版华为帐号认证登录的本地登录态。
 *
 * 只有 `store` product 会打开 `BuildProfile.MINK_HUAWEI_LOGIN`：此时应用
 * 首次启动必须经过账号认证页，拿到 Account Kit 返回的 openID / unionID 后
 * 写一份本地登录态；`default`（开源/侧载）product 该开关为 false，直接视为
 * 已登录，不依赖 AGC 配置，也不会调用 Account Kit。
 *
 * 本质是合规审核所需的认证门禁，不做服务端校验、不做会话过期；登录一次
 * 长期有效，直到用户在设置页主动退出登录。
 */
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import BuildProfile from 'BuildProfile';

export interface HuaweiAuthState {
  openID: string;
  unionID: string;
  avatarUri: string;
  nickName: string;
  /** 登录时间（毫秒时间戳），仅用于展示/排查。 */
  loginAt: number;
}

/** 当前构建是否需要华为帐号登录（由 product 的 buildProfileFields 生成）。 */
export function huaweiLoginRequired(): boolean {
  // 先赋给 boolean 再返回：BuildProfile 生成的是字面量 true/false，
  // 直接比较会分别报“恒真/恒假”的编译错误。
  const enabled: boolean = BuildProfile.MINK_HUAWEI_LOGIN;
  return enabled;
}

/** 登录态文件路径：与用户级 `.minkrc`、`app-settings.json` 同目录。 */
export function huaweiAuthPath(home: string): string {
  return `${home}/home/huawei-auth.json`;
}

/** 读取本地登录态；文件缺失、损坏或缺少 openID 都视为未登录。 */
export function loadHuaweiAuth(home: string): HuaweiAuthState | null {
  const path = huaweiAuthPath(home);
  try {
    if (!fileIo.accessSync(path)) {
      return null;
    }
    const parsed = JSON.parse(fileIo.readTextSync(path)) as HuaweiAuthState;
    const openID = typeof parsed.openID === 'string' ? parsed.openID : '';
    const unionID = typeof parsed.unionID === 'string' ? parsed.unionID : '';
    if (openID === '') {
      return null;
    }
    return {
      openID: openID,
      unionID: unionID,
      avatarUri: typeof parsed.avatarUri === 'string' ? parsed.avatarUri : '',
      nickName: typeof parsed.nickName === 'string' ? parsed.nickName : '',
      loginAt: typeof parsed.loginAt === 'number' ? parsed.loginAt : 0,
    };
  } catch (e) {
    console.info(`[mink-app] huawei auth state unreadable: ${(e as BusinessError).message}`);
    return null;
  }
}

/** 当前是否已认证：开源版恒定 true；商店版要求存在有效登录态。 */
export function isHuaweiLoggedIn(home: string): boolean {
  if (!huaweiLoginRequired()) {
    return true;
  }
  return loadHuaweiAuth(home) !== null;
}

/** 保存登录态。只落 openID / unionID / 头像昵称 / 时间；authorizationCode 一次性且短命，不存。 */
export function saveHuaweiAuth(
  home: string,
  openID: string,
  unionID: string,
  avatarUri: string = '',
  nickName: string = '',
): void {
  const dir = `${home}/home`;
  if (!fileIo.accessSync(dir)) {
    fileIo.mkdirSync(dir, true);
  }
  const state: HuaweiAuthState = {
    openID: openID,
    unionID: unionID,
    avatarUri: avatarUri,
    nickName: nickName,
    loginAt: Date.now(),
  };
  const file = fileIo.openSync(
    huaweiAuthPath(home),
    fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
  );
  fileIo.writeSync(file.fd, JSON.stringify(state, null, 2));
  fileIo.closeSync(file);
}

/** 退出登录：删除本地登录态。 */
export function clearHuaweiAuth(home: string): void {
  const path = huaweiAuthPath(home);
  try {
    if (fileIo.accessSync(path)) {
      fileIo.unlinkSync(path);
    }
  } catch (e) {
    console.info(`[mink-app] clear huawei auth failed: ${(e as BusinessError).message}`);
  }
}

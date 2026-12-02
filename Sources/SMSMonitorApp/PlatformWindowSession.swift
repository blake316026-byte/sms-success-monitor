import Foundation

enum PlatformWindowSession {
  private static let transientPaths = ["", "/", "/login", "/ga-auth", "/unlock-ip", "/.sms-monitor-memory-shell"]

  static func origin(_ url: URL) -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
    parts.scheme = scheme
    parts.host = host
    if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
    parts.path = "/"
    parts.query = nil
    parts.fragment = nil
    return parts.url
  }

  static func canCopy(_ current: URL, from start: URL) -> Bool {
    guard let configuredOrigin = origin(start), origin(current) == configuredOrigin else { return false }
    return !transientPaths.contains(current.path)
  }

  static let capture = #"""
    if (location.origin !== new URL(siteOrigin).origin || window.__smsMonitorSignedOut ||
        localStorage.getItem('__smsMonitorSignedOut') === '1') return {};
    const ss = sessionStorage, ls = localStorage;
    const parse = value => {
      try { return JSON.parse(value); } catch (_) { return value; }
    };
    const text = value => typeof value === 'string' ? value.trim() : '';
    const matches = user => user && (!expectedUser || user === expectedUser);
    const visible = el => Boolean(el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden');
    if ([...document.querySelectorAll('.xx-login,.admin-login')].some(visible)) return {};

    if (ss.getItem('tabIsLogin') === '1' || ss.getItem('isLogin') === '1') {
      const user = text(parse(ss.getItem('user'))?.operatorName);
      const localUser = text(parse(ls.getItem('OPERATOR_NAME')));
      const token = text(parse(ls.getItem('TOKEN')));
      const pageTokens = [ss.getItem('token'), ss.getItem('TOKEN')].map(key => text(parse(key))).filter(Boolean);
      if (!matches(user) || (localUser && localUser !== user) || !token ||
          !pageTokens.length || pageTokens.some(value => value !== token)) return {};
      const keys = ['user', 'token', 'TOKEN', 'isLogin', 'tabIsLogin', 'merchantPathName',
        'merchantParam', 'merchants', 'permission', 'platform', 'environment'];
      return Object.fromEntries(keys.flatMap(key => {
        const value = ss.getItem(key);
        return value === null ? [] : [[key, value]];
      }));
    }

    const users = new Set(), tokens = new Set(), fields = {};
    for (const store of [ss, ls]) {
      for (let i = 0; i < store.length; ++i) {
        const key = store.key(i);
        const raw = store.getItem(key);
        if (key === 'lt-user' || key.endsWith('-lt-user')) {
          const session = parse(raw);
          const user = text(session?.username || session?.account || session?.loginName || session?.id);
          const token = text(session?.token);
          if (!user || !token) continue;
          users.add(user);
          tokens.add(token);
          if (store === ss) fields[key] = raw;
        }
        if (store === ss && (key === 'COUNTRY' || key.endsWith('-COUNTRY'))) fields[key] = raw;
      }
    }
    return users.size === 1 && tokens.size === 1 && matches([...users][0]) ? fields : {};
    """#

  static let apply = #"""
    if (location.origin !== new URL(siteOrigin).origin ||
        localStorage.getItem('__smsMonitorSignedOut') === '1') return false;
    for (const [key, value] of Object.entries(fields))
      if (sessionStorage.getItem(key) === null) sessionStorage.setItem(key, value);
    return true;
    """#
}

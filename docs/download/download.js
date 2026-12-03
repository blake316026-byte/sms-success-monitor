(() => {
  'use strict';

  const layout = document.querySelector('[data-repository]');
  const repository = layout?.dataset.repository;
  const platforms = Array.from(document.querySelectorAll('[data-installer]'));
  if (!repository || platforms.length !== 2) return;

  const downloads = `https://github.com/${repository}/releases/download`;
  const notice = document.querySelector('[data-notice]');
  const version = document.querySelector('[data-version]');
  const checksumLink = document.querySelector('[data-checksum]');

  function findAsset(release, base, suffix) {
    const tag = release.tag_name;
    for (const name of [`${base}-${tag}${suffix}`, `${base}${suffix}`]) {
      const expectedUrl = `${downloads}/${tag}/${name}`;
      const asset = release.assets.find(item =>
        item?.name === name && item.state === 'uploaded' &&
        Number.isSafeInteger(item.size) && item.size > 0 &&
        item.browser_download_url === expectedUrl
      );
      if (asset) return asset;
    }
    return null;
  }

  async function refresh() {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 8000);
    try {
      const response = await fetch(`https://api.github.com/repos/${repository}/releases/latest`, {
        headers: { Accept: 'application/vnd.github+json' },
        cache: 'no-cache',
        signal: controller.signal,
      });
      if (!response.ok) throw new Error('Release lookup failed');

      const release = await response.json();
      if (typeof release.tag_name !== 'string' || !/^v\d+\.\d+\.\d+$/.test(release.tag_name) ||
          release.draft || release.prerelease || !Array.isArray(release.assets)) {
        throw new Error('Invalid release');
      }

      const assets = platforms.map(platform =>
        findAsset(release, platform.dataset.installer, platform.dataset.suffix)
      );
      if (assets.some(asset => !asset)) throw new Error('Expected installer missing');

      const sizeFormat = new Intl.NumberFormat('zh-CN', { maximumFractionDigits: 1 });
      platforms.forEach((platform, index) => {
        const asset = assets[index];
        platform.querySelector('[data-download]').href = asset.browser_download_url;
        platform.querySelector('[data-size]').textContent = `${sizeFormat.format(asset.size / 1e6)} MB`;
      });
      version.textContent = release.tag_name;
      const checksum = findAsset(release, 'SHA256SUMS', '.txt');
      if (checksum) checksumLink.href = checksum.browser_download_url;
      else checksumLink.hidden = true;
    } catch {
      notice.hidden = false;
    } finally {
      clearTimeout(timeout);
    }
  }

  refresh();
})();

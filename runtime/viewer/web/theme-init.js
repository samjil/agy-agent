// 첫 그리기 전에 저장된 라이트 · 다크 설정을 적용해 깜빡임을 막는다.
// 서버 CSP(script-src 'self')가 인라인 스크립트를 막으므로 index.html 에 두지 않고 이 파일로 불러온다.
(function () {
  var pref = 'system';
  try {
    var v = localStorage.getItem('samjil.v2.theme');
    if (!v && localStorage.getItem('samjil.v2.legacyMigrated') !== '1') {
      v = localStorage.getItem('samjil-viewer-theme');
    }
    if (v === 'light' || v === 'dark') {
      pref = v;
    }
  } catch (e) {}
  var light = false;
  try {
    light = Boolean(
      window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches,
    );
  } catch (e) {}
  var theme = pref === 'system' ? (light ? 'light' : 'dark') : pref;
  var root = document.documentElement;
  root.classList.toggle('dark', theme === 'dark');
  root.setAttribute('data-theme', theme);
  root.setAttribute('data-theme-pref', pref);
  if (root.style) {
    root.style.colorScheme = theme;
  }
})();

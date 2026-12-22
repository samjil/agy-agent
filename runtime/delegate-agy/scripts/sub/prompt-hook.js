// prompt-hook.js
// Claude Code UserPromptSubmit · PreToolUse 훅(Node 판). 자주 돌기 때문에 빠르게(PowerShell 판은 약 0.6초, 이 판은 약 0.1초).
// session-start-hook.ps1 -Event UserPromptSubmit / -Event PreToolUse 와 같은 일을 한다:
//   - 기본(UserPromptSubmit): 컨텍스트가 기준(AGY_CTX_SUBAGENT_THRESHOLD, 없으면 200k)을 넘으면 "위임하면 agy 제출을 서브에이전트에" 한 줄.
//     크기는 표준 입력 JSON 의 transcript_path(대화 기록) 끝에서 마지막 응답의 usage 로 읽는다.
//     또한 새 릴리스 캐시가 설치본보다 새로우면 세션·버전마다 한 번 업데이트 안내 한 줄을 출력하고, 캐시가 1시간 넘었으면 update-check.ps1 -Fetch 를 백그라운드로 띄운다.
//   - 사용자가 위임을 껐으면(primary-pause.flag, 쓸 수 있는 부계정도 없음) 위임을 권하는 줄과 관문을 내지 않고, 세션마다 상태가 바뀔 때 한 줄 알린다.
//   - --event PreToolUse: Agent/Task 도구 호출 시 세션마다 처음 한 번 agy 위임 관문(deny), 두 번째부터는 참고 안내(additionalContext).
// 어떤 오류에도 종료 코드 0.
// 사용: node prompt-hook.js [--transcript <대화 기록>] [--event PreToolUse]   (Node 가 없으면 등록기가 PowerShell 판을 건다)
"use strict";
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn, spawnSync } = require("child_process");

const GATE_DENY_MSG = "[samjil-delegate-agy] Agent 도구 관문(세션마다 처음 한 번): 코드 · 문서 · 설정 파일 · xlsx/pptx 를 고치거나 만드는 일은 samjil-delegate-agy 규칙상 Agy 위임이 먼저다. Agy 대상이면 samjil-delegate-agy 스킬을 불러와 submit-task 로 제출한다(컨텍스트가 크면 서브에이전트에게 Agy 제출 · 대기 · 검토를 맡긴다). Agy 로 못 하는 일(DB 조회 · VPN · 브라우저 · 메일 · 대화 맥락 판단)이거나 Agy 가 실패 · 시간 초과했으면 같은 Agent 호출을 다시 하면 통과한다.";
const GATE_NOTE_MSG = "[samjil-delegate-agy] 참고: 파일을 고치거나 만드는 일은 Agent 도구보다 Agy 위임(samjil-delegate-agy)이 먼저다. Agent 도구는 Agy 로 못 하는 일이거나 Agy 가 실패 · 시간 초과했을 때만 쓴다.";
// session-start-hook.ps1 의 $script:DelegationMsg 와 같게 유지한다.
const DELEGATION_MSG = {
  OFF: "[samjil-delegate-agy] Agy 위임이 꺼져 있다(사용자가 주계정 위임을 껐고 쓸 수 있는 부계정이 없다). 위임을 시도하지 말고 직접 처리한다: submit-task 로 제출하지 않고, 서브에이전트에게도 Agy 제출을 맡기지 않는다. 다른 안내나 스킬의 '위임이 먼저'보다 이 상태가 우선이다. 사용자에게 Agy 가 일한다고 말하지 않는다. 다시 켜는 것은 사용자가 뷰어에서 한다.",
  API_ONLY: "[samjil-delegate-agy] 주계정 위임이 꺼져 있고 쓸 수 있는 부계정이 없다. Gemini API 로 가는 작은 위임(@model: quick · build, @cmd · @mode · @session · @account 없음)만 제출되고, 나머지는 위임을 시도하지 말고 직접 처리한다. 다른 안내나 스킬의 '위임이 먼저'보다 이 상태가 우선이다.",
  ON: "[samjil-delegate-agy] Agy 위임이 다시 켜졌다. 앞서 알린 꺼짐은 끝났고, 평소 위임 규칙(samjil-delegate-agy 스킬)을 따른다."
};
const READONLY_SUBAGENTS = new Set(["explore", "plan", "claude-code-guide", "web-fetch", "statusline-setup"]);

function arg(name) {
  const i = process.argv.indexOf(name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : "";
}

// 표준 입력(Claude Code 가 주는 JSON)을 읽는다. 입력이 터미널이면(손으로 실행) 읽지 않는다.
function readStdin() {
  try {
    if (process.stdin.isTTY) return "";
    return fs.readFileSync(0, "utf8");
  } catch (e) { return ""; }
}

// 대화 기록 끝에서 마지막 Claude 응답의 컨텍스트 크기(입력 + 캐시 쓰기 + 캐시 읽기 + 출력). 끝 64KB, 없으면 512KB 까지.
function lastContextTokens(file) {
  let fd;
  try {
    fd = fs.openSync(file, "r");
    const len = fs.fstatSync(fd).size;
    for (const tail of [65536, 524288]) {
      const n = Math.min(len, tail);
      const buf = Buffer.alloc(n);
      fs.readSync(fd, buf, 0, n, len - n);
      const lines = buf.toString("utf8").split(/\r?\n/);
      for (let i = lines.length - 1; i >= 0; i--) {
        const ln = lines[i];
        if (!ln || ln.indexOf('"usage"') < 0 || ln.indexOf('"assistant"') < 0) continue;
        let o;
        try { o = JSON.parse(ln); } catch (e) { continue; }
        const msg = o && o.message;
        if (!o || o.type !== "assistant" || !msg || !msg.usage || !msg.model || msg.model === "<synthetic>") continue;
        const u = msg.usage;
        return (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0) + (u.cache_read_input_tokens || 0) + (u.output_tokens || 0);
      }
      if (n >= len) break;
    }
  } catch (e) { /* 없음 */ } finally { if (fd !== undefined) try { fs.closeSync(fd); } catch (e) {} }
  return 0;
}

function writeJsonLine(obj) {
  process.stdout.write(JSON.stringify(obj) + "\n");
}

// 위임 상태(ON · API_ONLY · OFF). 스위치가 켜져 있으면 파일 하나만 보고 끝난다(빠른 길).
// 꺼져 있을 때만 agy-delegation-state.ps1 로 부계정 · API 까지 확인한다. 확인하지 못하면 사용자의 뜻대로 꺼진 것으로 본다.
// 그 확인은 약 2초가 걸려 결과를 캐시한다(성공 10분, 실패·시간 초과 가정 OFF 는 60초; 스위치를 다시 껐다 켜면 파일 시각이 바뀌어 새로 확인한다).
const DELEGATION_CACHE_TTL_MS = 600000;
const DELEGATION_FAIL_CACHE_TTL_MS = 60000;

function delegationState() {
  const rt = process.env.AGY_DELEGATE_RUNTIME || path.join(os.homedir(), ".samjil", "delegate-agy", "runtime");
  if (process.env.AGY_SUB_SLOT) return "ON";
  let flagTime;
  try { flagTime = fs.statSync(path.join(rt, "primary-pause.flag")).mtimeMs; } catch (e) { return "ON"; }
  const cacheFile = path.join(delegationNoticeDir(), "state-cache.json");
  try {
    const c = JSON.parse(fs.readFileSync(cacheFile, "utf8").replace(/^\uFEFF/, ""));
    const age = Date.now() - c.at;
    const ttl = c.failed ? DELEGATION_FAIL_CACHE_TTL_MS : DELEGATION_CACHE_TTL_MS;
    if (c.rt === rt && Math.abs(Number(c.flagTime) - flagTime) < 1 && age >= 0 && age < ttl && DELEGATION_MSG[c.state]) return c.state;
  } catch (e) {}
  const res = queryDelegationState(rt);
  try {
    fs.mkdirSync(delegationNoticeDir(), { recursive: true });
    fs.writeFileSync(cacheFile, JSON.stringify({ rt, flagTime, state: res.state, failed: res.failed, at: Date.now() }), "utf8");
  } catch (e) {}
  return res.state;
}

function delegationNoticeDir() {
  return process.env.AGY_DELEGATION_NOTICE_DIR || path.join(os.tmpdir(), "samjil-delegation-notice");
}

function queryDelegationState(rt) {
  try {
    const r = spawnSync("powershell.exe",
      ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path.join(__dirname, "agy-delegation-state.ps1"), "-RuntimeDir", rt],
      { encoding: "utf8", timeout: 8000, windowsHide: true });
    if (!r.error && !r.signal) {
      const word = String(r.stdout || "").trim();
      if (word === "ON" || word === "API_ONLY" || word === "OFF") {
        return { state: word, failed: false };
      }
    }
  } catch (e) {}
  return { state: "OFF", failed: true };
}

// 세션마다 상태가 바뀔 때만 한 줄. 세션 도중에 사용자가 끄거나 켜도 다음 질문에서 알린다. 처음부터 켜져 있으면 조용하다.
function delegationNotice(state, sessionId) {
  const sid = String(sessionId || "").replace(/[^A-Za-z0-9_-]/g, "");
  if (!sid) {
    if (state !== "ON") process.stdout.write(DELEGATION_MSG[state] + "\n");
    return;
  }
  const dir = delegationNoticeDir();
  const marker = path.join(dir, sid);
  let seen = "ON";
  try { seen = fs.readFileSync(marker, "utf8").trim(); } catch (e) {}
  if (seen === state) return;
  try {
    fs.mkdirSync(dir, { recursive: true });
    const cutoff = Date.now() - 7 * 86400 * 1000;
    for (const f of fs.readdirSync(dir)) {
      const p = path.join(dir, f);
      try {
        const st = fs.statSync(p);
        if (st.isFile() && st.mtimeMs < cutoff) fs.unlinkSync(p);
      } catch (e) {}
    }
    fs.writeFileSync(marker, state, "utf8");
  } catch (e) {}
  process.stdout.write(DELEGATION_MSG[state] + "\n");
}

function handlePreToolUse() {
  const mode = String(process.env.AGY_AGENT_GATE || "").trim().toLowerCase();
  if (mode === "off") return;
  const raw = readStdin().replace(/^\uFEFF/, "").trim();
  if (!raw) return;
  let j;
  try { j = JSON.parse(raw); } catch (e) { return; }
  if (!j || typeof j !== "object") return;
  const tool = String(j.tool_name || "");
  if (tool !== "Agent" && tool !== "Task") return;
  const ti = j.tool_input && typeof j.tool_input === "object" ? j.tool_input : {};
  const sub = String(ti.subagent_type || "").trim();
  if (sub && (READONLY_SUBAGENTS.has(sub.toLowerCase()) || /(explor|review|analyz|guide)/i.test(sub))) return;
  const prompt = String(ti.prompt || "");
  const desc = String(ti.description || "");
  const passRe = /(submit-task|samjil-delegate-agy|\bagy\b)/i;
  if (passRe.test(prompt) || passRe.test(desc)) return;
  // 위임이 꺼져 있으면 Agent 도구를 막거나 Agy 를 권하지 않는다
  if (delegationState() !== "ON") return;

  const noteOut = { hookSpecificOutput: { hookEventName: "PreToolUse", additionalContext: GATE_NOTE_MSG } };
  if (mode === "note") {
    writeJsonLine(noteOut);
    return;
  }
  const sid = String(j.session_id || "").replace(/[^A-Za-z0-9_-]/g, "");
  if (!sid) {
    writeJsonLine(noteOut);
    return;
  }
  const dir = process.env.AGY_AGENT_GATE_DIR || path.join(os.tmpdir(), "samjil-agent-gate");
  const marker = path.join(dir, sid);
  if (fs.existsSync(marker)) {
    writeJsonLine(noteOut);
    return;
  }
  try {
    fs.mkdirSync(dir, { recursive: true });
    const cutoff = Date.now() - 7 * 86400 * 1000;
    for (const f of fs.readdirSync(dir)) {
      const p = path.join(dir, f);
      try {
        const st = fs.statSync(p);
        if (st.isFile() && st.mtimeMs < cutoff) fs.unlinkSync(p);
      } catch (e) {}
    }
    fs.writeFileSync(marker, "");
  } catch (e) {}
  writeJsonLine({
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: GATE_DENY_MSG
    }
  });
}

function parseVersion(text) {
  if (typeof text !== "string") return null;
  const t = text.replace(/^\uFEFF/, "").trim();
  const m = /^(?:(\d+\.\d+\.\d+) )?([0-9a-f]{7,40}) (\d{4}-\d{2}-\d{2})( dev)?$/.exec(t);
  if (!m) return null;
  const semver = m[1] || null;
  let major = null;
  let minor = null;
  let patch = null;
  if (semver !== null) {
    const parts = semver.split(".").map(Number);
    major = parts[0];
    minor = parts[1];
    patch = parts[2];
  }
  const dateStr = m[3];
  const [yStr, moStr, dStr] = dateStr.split("-");
  const year = Number(yStr);
  const month = Number(moStr);
  const day = Number(dStr);
  const dt = new Date(Date.UTC(year, month - 1, day));
  if (
    dt.getUTCFullYear() !== year ||
    dt.getUTCMonth() + 1 !== month ||
    dt.getUTCDate() !== day
  ) {
    return null;
  }
  return { semver, major, minor, patch, hash: m[2], date: dateStr, dev: Boolean(m[4]), text: t };
}

function isVersionNewer(local, remote) {
  if (!local || !remote) return false;
  if (local.major !== null && remote.major !== null) {
    if (remote.major !== local.major) return remote.major > local.major;
    if (remote.minor !== local.minor) return remote.minor > local.minor;
    if (remote.patch !== local.patch) return remote.patch > local.patch;
  }
  if (local.dev) return remote.date > local.date;
  if (remote.date > local.date) return true;
  if (remote.date === local.date && remote.hash !== local.hash) return true;
  return false;
}

// 새 릴리스 캐시를 읽어 세션·버전마다 한 번 알리고, 캐시가 1시간 넘었으면 백그라운드 수집을 띄운다.
function updateNotice(sessionId) {
  try {
    const installRoot = process.env.SAMJIL_INSTALL_ROOT || path.join(os.homedir(), ".samjil");
    if (process.env.SAMJIL_NO_UPDATE_CHECK === "1") return;
    if (fs.existsSync(path.join(installRoot, "no-update-check"))) return;

    let localVer = null;
    try {
      localVer = parseVersion(fs.readFileSync(path.join(installRoot, "VERSION"), "utf8"));
    } catch (e) {}

    let cache = null;
    try {
      const rawCache = fs.readFileSync(path.join(installRoot, "cache", "update-check.json"), "utf8").replace(/^\uFEFF/, "").trim();
      if (rawCache) {
        const parsed = JSON.parse(rawCache);
        if (parsed && typeof parsed === "object") cache = parsed;
      }
    } catch (e) {}

    const remoteVer = cache && typeof cache.latest === "string" ? parseVersion(cache.latest) : null;
    if (isVersionNewer(localVer, remoteVer)) {
      const msg = "agy-agent 새 버전 " + remoteVer.text + " 이 나왔다(설치본 " + localVer.text + "). 이번 답변에서 사용자에게 한 번만 짧게 알리고 업데이트 방법을 안내한다: PowerShell 에서 irm https://raw.githubusercontent.com/samjil/agy-agent/main/install.ps1 | iex, 또는 새 압축 팩의 Install.cmd. 확인을 끄려면 설치 때 -NoUpdateCheck.\n";
      const sid = String(sessionId || "").replace(/[^A-Za-z0-9_-]/g, "");
      if (!sid) {
        process.stdout.write(msg);
      } else {
        const dir = process.env.AGY_UPDATE_NOTICE_DIR || path.join(os.tmpdir(), "samjil-update-notice");
        const marker = path.join(dir, sid);
        let seen = "";
        try {
          if (fs.existsSync(marker)) seen = fs.readFileSync(marker, "utf8").replace(/^\uFEFF/, "").trim();
        } catch (e) {}
        if (seen !== remoteVer.text) {
          try {
            fs.mkdirSync(dir, { recursive: true });
            const cutoff = Date.now() - 7 * 86400 * 1000;
            for (const f of fs.readdirSync(dir)) {
              const p = path.join(dir, f);
              try {
                const st = fs.statSync(p);
                if (st.isFile() && st.mtimeMs < cutoff) fs.unlinkSync(p);
              } catch (e) {}
            }
            fs.writeFileSync(marker, remoteVer.text, "utf8");
          } catch (e) {}
          process.stdout.write(msg);
        }
      }
    }

    if (process.env.AGY_TEST_NO_UPDATE_FETCH !== "1") {
      let fetchDue = false;
      if (!cache || !cache.checked_at) {
        fetchDue = true;
      } else {
        const t = Date.parse(String(cache.checked_at));
        if (!Number.isFinite(t) || (Date.now() - t) >= 3600 * 1000) fetchDue = true;
      }
      if (fetchDue) {
        try {
          const updateScript = path.join(__dirname, "update-check.ps1");
          if (fs.existsSync(updateScript)) {
            const cacheDir = path.join(installRoot, "cache");
            const lockFile = path.join(cacheDir, "update-fetch.lock");
            let lockFresh = false;
            try {
              const st = fs.statSync(lockFile);
              if ((Date.now() - st.mtimeMs) < 60 * 1000) lockFresh = true;
            } catch (e) {}
            if (!lockFresh) {
              fs.mkdirSync(cacheDir, { recursive: true });
              fs.writeFileSync(lockFile, "");
              const child = spawn(
                "powershell.exe",
                ["-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", updateScript, "-Fetch", "-InstallRoot", installRoot],
                { detached: true, stdio: "ignore", windowsHide: true }
              );
              child.unref();
            }
          }
        } catch (e) {}
      }
    }
  } catch (e) {}
}

function main() {
  if (arg("--event") === "PreToolUse") {
    handlePreToolUse();
    return;
  }
  let inputObj = null;
  try {
    // 입력 앞에 BOM 이 붙어 오는 경우가 있어(Windows 의 일부 파이프) 떼고 읽는다
    const raw = readStdin().replace(/^\uFEFF/, "").trim();
    if (raw) {
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === "object") inputObj = parsed;
    }
  } catch (e) { inputObj = null; }

  const transcript = arg("--transcript") || (inputObj && inputObj.transcript_path ? String(inputObj.transcript_path) : "");
  const sessionId = inputObj && inputObj.session_id ? String(inputObj.session_id) : "";

  const state = delegationState();
  delegationNotice(state, sessionId);

  if (transcript && state === "ON") {
    let threshold = 200000;
    const envTh = process.env.AGY_CTX_SUBAGENT_THRESHOLD;
    if (envTh && /^\d+$/.test(envTh)) threshold = parseInt(envTh, 10);
    const ctx = lastContextTokens(transcript);
    if (ctx > threshold) {
      process.stdout.write("[컨텍스트 " + Math.round(ctx / 1000) + "k] 기준 " + Math.floor(threshold / 1000) + "k 를 넘었다: 이번 작업을 위임하면 samjil-delegate-agy 로 Agy 에 제출한다. 제출 · 대기 · diff 검토 · 시험은 서브에이전트 하나(저렴한 모델)가 대신 맡고, 본 세션은 5줄 보고(통과 여부 · 바뀐 파일 · 걱정)만 받는다. Agy 로 못 하는 일(DB · VPN · 브라우저 · 메일)만 서브에이전트가 직접 하고, 대화 맥락이 필요한 판단은 본 세션이 한다.\n");
    }
  }
  updateNotice(sessionId);
}

try { main(); } catch (e) { /* 훅 오류가 질문을 막으면 안 된다 */ }
process.exitCode = 0;

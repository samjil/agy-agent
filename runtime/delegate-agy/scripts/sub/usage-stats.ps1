# usage-stats.ps1
# 뷰어의 "실측 통계"(#/stats) 수집기입니다. Claude 대화 기록(~/.claude/projects/*/<세션>.jsonl)을 읽어 질문 한 건마다
# 직접/위임/대화, Claude 모델, 소요 시간, 토큰(입력 · 캐시 쓰기 · 캐시 읽기 · 출력)을 위임 DB 의 usage_questions 에 담고,
# 위임 기록(tasks) · 사유 기록(usage_notes, claude-meta 의 reason)을 붙입니다. 측정된 값만 다룹니다(예상 · 보정 · 환산 없음).
#
# 쓰는 법:
#   . usage-stats.ps1                      함수만 정의한다(뷰어 서버가 이렇게 부른다. agy-db.ps1 이 먼저 올라와 있어야 한다)
#   usage-stats.ps1 -UsageCollect -UsageDbPath <delegate.db> [-UsageProjectsDir <폴더>] [-UsageRuntimeDir <런타임 폴더>]
#                                          한 번 수집하고 끝난다(뷰어가 /api/v2/stats 요청 때 창 없는 별도 프로세스로 띄운다)
#
# 수집 규칙:
#   - 파일마다 지난번 위치(usage_files.offset)부터 이어 읽는다. 위치는 "그 파일의 마지막 질문이 시작한 줄"이라, 진행 중이던 질문은 다음 수집 때 다시 계산된다.
#   - 질문의 시작 = 사람이 보낸 메시지. 알림(<task-notification>) · 슬래시 명령 기록 · 압축 이어가기 · 다른 세션의 메시지 · 깨우기는 질문이 아니고 바로 앞 질문에 붙는다.
#   - 위임 = 그 질문 안에서 submit-task 를 부른 셸 명령의 결과에 "submitted: <작업ID>" 가 있다(또는 claude-meta 가 그 세션 · 그 시각의 작업을 가리킨다).
#     도구를 하나도 안 썼으면 chat, 나머지는 direct.
#   - 소요 시간 = 질문부터 마지막 이벤트까지에서 30분 넘게 빈 구간을 뺀 것. 총 토큰 = 입력 + 캐시 쓰기 + 출력(캐시 읽기는 따로).
#   - 질문 원문은 앞 60자만(붙여 넣은 내용 · 시스템 알림은 떼고, 전화번호 · 주민번호 모양은 * 로). 90일 지난 행은 지운다.
# 테스트: tests\delegate-agy\usage-stats.tests.ps1

param(
    [switch]$UsageCollect,
    [string]$UsageDbPath = "",
    [string]$UsageProjectsDir = "",
    [string]$UsageRuntimeDir = "",
    [int]$UsageRetentionDays = 90,
    [string]$UsageAgyBrainDir = ""
)

# 이 파일이 있는 폴더(옆의 agy-models.ps1 로 agy 모델 이름을 짧게 만든다)
$script:AgyUsageScriptDir = $PSScriptRoot

$script:AgyUsageSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;

namespace AgyUsage
{
    public class Question
    {
        public string QTs = "", EndTs = "", Project = "", Model = "", Effort = "", Preview = "";
        public long Offset;
        public int Calls, DurSec;
        public long In, Cc, Cc1h, Cr, Out;
        // 본 세션에서 가장 컸던 한 호출의 컨텍스트(입력 + 캐시 쓰기 + 캐시 읽기)와 그 호출의 모델
        public long CtxTokens;
        public string CtxModel = "";
        public string ModelTokensJson = "";
        public bool HasTool, Auto;
        public List<string> TaskIds = new List<string>();
        internal Dictionary<string, long[]> Usage = new Dictionary<string, long[]>();
        internal Dictionary<string, string> UsageModel = new Dictionary<string, string>();
        internal Dictionary<string, int> Models = new Dictionary<string, int>();
        internal Dictionary<string, int> Efforts = new Dictionary<string, int>();
        internal Dictionary<string, long[]> ModelTokens = new Dictionary<string, long[]>();
        internal string FirstModel = "";
        internal string OrchestratorPlanner = "";
        internal bool IsOrchestrator;
        internal bool HadModelSettingChange;
        internal bool HadDirectEditWithoutPlanExit;
        internal DateTime Last;
        internal double Dur;
    }

    public class SubagentScanResult
    {
        public string FirstTs = "", LastTs = "";
        public int Calls;
        public long In, Cc, Cc1h, Cr, Out;
        public Dictionary<string, long[]> ModelTokens = new Dictionary<string, long[]>();
        public List<string> TaskIds = new List<string>();
    }

    public class ScanResult
    {
        public List<Question> Questions = new List<Question>();
        public long NextOffset;
        public bool IsDelegationWatcher;
    }

    public class Scanner
    {
        const double MaxGapSec = 1800;
        static readonly Regex Submitted = new Regex(@"(?m)^submitted:\s*((?:claude|agy)_\d+_\d+)\s*$");
        static readonly Regex CrossSessionMsg = new Regex(@"<cross-session-message\b[^>]*>([\s\S]*?)</cross-session-message>", RegexOptions.Singleline);
        static readonly Regex Reminder = new Regex(@"<system-reminder>.*?</system-reminder>", RegexOptions.Singleline);
        static readonly Regex Pasted = new Regex(@"<pasted_content[^>]*>.*?</pasted_content[^>]*>", RegexOptions.Singleline);
        static readonly Regex CmdName = new Regex(@"<command-name>(.*?)</command-name>", RegexOptions.Singleline);
        static readonly Regex CmdArgs = new Regex(@"<command-args>(.*?)</command-args>", RegexOptions.Singleline);
        static readonly Regex SchedName = new Regex(@"<scheduled-task[^>]*\bname=""([^""]*)""");
        static readonly Regex Space = new Regex(@"\s+");
        static readonly Regex Phone = new Regex(@"0\d{1,2}[\s.-]?\d{3,4}[\s.-]?\d{4}");
        static readonly Regex Rrn = new Regex(@"\d{6}[\s-]?[1-8]\d{6}");
        static readonly Regex Digit = new Regex(@"\d");
        static readonly Regex AgSubmitted = new Regex(@"(?m)^submitted:\s*((?:claude|agy)_\d{9,11}_\d+)\s*$");
        static readonly Regex SubmitTaskFileRx = new Regex(@"(?i)(?:^|[\s""'\\/}])submit-task\.ps1(?=$|[\s""';|&)])");
        static readonly Regex SubmitTaskDirectHeadRx = new Regex(@"(?i)^(?:[^\s""';|&]*[\\/])?submit-task\.ps1$");
        static readonly Regex PsDirectHeadRx = new Regex(@"(?i)^(?:[^\s""';|&]*[\\/])?(?:powershell|pwsh)(?:\.exe)?$");
        static readonly Regex PsVarValueRx = new Regex(@"(?i)^\s*[""']?(?:[^\s""';|&]*[\\/])?(?:powershell|pwsh)(?:\.exe)?(?=$|[\s""'])");
        static readonly Regex PsAssignRx = new Regex(@"^\$(?:(?:script|local|global|private):)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([\s\S]+)$");
        static readonly Regex BashAssignTokenRx = new Regex(@"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$");
        static readonly Regex VarRefExactRx = new Regex(@"^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))$");
        static readonly Regex VarRefAnyRx = new Regex(@"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))");
        // 명령 앞에 붙는 말(함수 정의 이름(){ · do · then · timeout N · 괄호 · 결과를 받는 대입)은 떼고 실행 위치를 본다
        static readonly Regex StmtPrefixRx = new Regex(@"(?i)^(?:(?:function\s+)?[A-Za-z_][\w-]*\s*\(\)\s*\{\s*|[A-Za-z_]\w*=[^\s"";|&()]*\s+(?=timeout\s)|(?:do|then|else|elif|if|while|time|nohup|exec|command|!)\s+|timeout\s+(?:-\S+\s+)*\d+[smhd]?\s+|[({]\s*|(?:\$[A-Za-z_]\w*\s*=|[A-Za-z_]\w*=)\s*\$?\(\s*|\$[A-Za-z_]\w*\s*=\s*(?=(?:[^\s""';|&]*[\\/])?(?:powershell|pwsh)(?:\.exe)?(?:\s|$)))");
        static readonly Regex ReadFileHeaderRx = new Regex(@"(?m)^(?:Showing lines \d+-\d+ of \d+|Partial read \(lines \d+-\d+ of \d+\))");
        static readonly Regex AgUserReq = new Regex(@"<USER_REQUEST>([\s\S]*?)</USER_REQUEST>");
        static readonly Regex AgStripMeta = new Regex(@"<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|CONTEXT_SUMMARY)>[\s\S]*?</(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|CONTEXT_SUMMARY)>");
        static readonly Regex AgUserInfo = new Regex(@"<user_information>([\s\S]*?)</user_information>");
        static readonly Regex AgCmdWorkDir = new Regex(@"(?m)^Command Working Directory:\s*(.+)$");
        static readonly Regex AgActiveWs = new Regex(@"(?m)Active Workspaces:\s*(?:\r?\n)+\s*-\s*(.+)$");
        static readonly Regex AgWatcherGoal = new Regex(@"^\s*\[1\.\s*Goal\]");
        static readonly Regex AgWatcherPrompt = new Regex(@"delegate-agy[\\/]runtime[\\/]prompts[\\/]prompt_", RegexOptions.IgnoreCase);
        static readonly Regex AgSettingsBlock = new Regex(@"<USER_SETTINGS_CHANGE>([\s\S]*?)</USER_SETTINGS_CHANGE>", RegexOptions.Singleline);
        static readonly Regex AgModelSetting = new Regex(@"Model Selection`\s+from\b[^\r\n<]*?\bto\s+([^\r\n<]+?)(?:\.(?:\s|$)|$)", RegexOptions.IgnoreCase);
        static readonly string[] NotQuestionPrefix = new string[] {
            "<task-notification", "<local-command-", "<command-name", "<command-message", "<system-reminder",
            "<agent-message", "<teammate-message", "This session is being continued from a previous conversation" };

        readonly ScanResult result = new ScanResult();
        readonly HashSet<string> submitCalls = new HashSet<string>();
        Question cur;
        bool pendingAuto;

        static Dictionary<string, object> D(object o) { return o as Dictionary<string, object>; }
        static object V(Dictionary<string, object> d, string k) { object v; if (d != null && d.TryGetValue(k, out v)) { return v; } return null; }
        static string S(Dictionary<string, object> d, string k) { return V(d, k) as string; }
        static bool B(Dictionary<string, object> d, string k) { object v = V(d, k); return (v is bool) && (bool)v; }
        static long N(Dictionary<string, object> d, string k)
        {
            object v = V(d, k);
            if (v == null || v is string || v is bool) { return 0; }
            try { return Convert.ToInt64(v); } catch { return 0; }
        }
        static string Iso(DateTime t) { return t.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture) + "Z"; }

        static string MaskDigits(Match m) { return Digit.Replace(m.Value, "*"); }

        // 질문 원문에서 미리보기(앞 60자)를 만든다. 사용자 글만 남기고 번호 모양은 가린다.
        public static string MakePreview(string text, bool hasImage)
        {
            string s = text ?? "";
            bool pasted = Pasted.IsMatch(s);
            s = Pasted.Replace(Reminder.Replace(s, " "), " ");
            string t = s.TrimStart();
            if (t.StartsWith("<scheduled-task", StringComparison.Ordinal))
            {
                Match sm = SchedName.Match(t);
                s = "예약 작업" + (sm.Success ? ": " + sm.Groups[1].Value : "");
            }
            else if (t.StartsWith("<command-", StringComparison.Ordinal))
            {
                Match nm = CmdName.Match(t);
                Match am = CmdArgs.Match(t);
                s = (nm.Success ? nm.Groups[1].Value : "") + " " + (am.Success ? am.Groups[1].Value : "");
            }
            s = Space.Replace(s, " ").Trim();
            s = Phone.Replace(Rrn.Replace(s, new MatchEvaluator(MaskDigits)), new MatchEvaluator(MaskDigits));
            if (s.Length > 60) { s = s.Substring(0, 60); }
            if (s.Length == 0) { s = hasImage ? "(이미지)" : (pasted ? "(붙여 넣은 내용)" : ""); }
            return s;
        }

        void Touch(DateTime ts)
        {
            if (cur == null) { return; }
            double gap = (ts - cur.Last).TotalSeconds;
            if (gap > 0 && gap <= MaxGapSec) { cur.Dur += gap; }
            if (ts > cur.Last) { cur.Last = ts; }
        }

        void Start(DateTime ts, long offset, string preview, bool auto, string cwd)
        {
            cur = new Question();
            cur.QTs = Iso(ts);
            cur.Last = ts;
            cur.Offset = offset;
            cur.Preview = preview;
            cur.Auto = auto;
            cur.Project = cwd ?? "";
            result.Questions.Add(cur);
            pendingAuto = false;
        }

        static string SerializeModelTokens(Dictionary<string, long[]> map)
        {
            if (map == null || map.Count == 0) { return ""; }
            List<KeyValuePair<string, long[]>> list = new List<KeyValuePair<string, long[]>>(map);
            list.Sort(delegate(KeyValuePair<string, long[]> a, KeyValuePair<string, long[]> b)
            {
                long ta = a.Value[0] + a.Value[2] + (a.Value.Length > 4 ? a.Value[4] : 0);
                long tb = b.Value[0] + b.Value[2] + (b.Value.Length > 4 ? b.Value[4] : 0);
                int cmp = tb.CompareTo(ta);
                return cmp != 0 ? cmp : StringComparer.OrdinalIgnoreCase.Compare(a.Key, b.Key);
            });
            JavaScriptSerializer js = new JavaScriptSerializer();
            List<Dictionary<string, object>> arr = new List<Dictionary<string, object>>(list.Count);
            foreach (KeyValuePair<string, long[]> kv in list)
            {
                Dictionary<string, object> item = new Dictionary<string, object>();
                item["model"] = kv.Key;
                item["input"] = kv.Value[0];
                item["cache"] = kv.Value[1];
                item["output"] = kv.Value[2];
                item["calls"] = kv.Value[3];
                if (kv.Value.Length > 4 && kv.Value[4] > 0) { item["cc"] = kv.Value[4]; }
                if (kv.Value.Length > 5 && kv.Value[5] > 0) { item["cc1h"] = kv.Value[5]; }
                arr.Add(item);
            }
            return js.Serialize(arr);
        }

        static void AddModelTokens(Dictionary<string, long[]> map, string model, long inp, long cr, long outp, long calls, long cc = 0, long cc1h = 0)
        {
            string key = string.IsNullOrEmpty(model) ? "antigravity" : model;
            long[] arr;
            if (!map.TryGetValue(key, out arr))
            {
                arr = new long[6];
                map[key] = arr;
            }
            arr[0] += inp;
            arr[1] += cr;
            arr[2] += outp;
            arr[3] += calls;
            arr[4] += cc;
            arr[5] += cc1h;
        }

        static void Finish(Question q)
        {
            int best = 0;
            foreach (KeyValuePair<string, long[]> u in q.Usage)
            {
                q.In += u.Value[0]; q.Cc += u.Value[1]; q.Cr += u.Value[2]; q.Out += u.Value[3]; q.Cc1h += u.Value[4];
                string um;
                if (q.UsageModel.TryGetValue(u.Key, out um) && !string.IsNullOrEmpty(um))
                {
                    AddModelTokens(q.ModelTokens, um, u.Value[0], u.Value[2], u.Value[3], 1, u.Value[1], u.Value[4]);
                }
            }
            foreach (KeyValuePair<string, int> m in q.Models)
            {
                if (m.Value > best) { best = m.Value; q.Model = m.Key; }
            }
            best = 0;
            foreach (KeyValuePair<string, int> e in q.Efforts)
            {
                if (e.Value > best) { best = e.Value; q.Effort = e.Key; }
            }
            if (q.Usage.Count > 0) { q.Calls = q.Usage.Count; }
            if (q.IsOrchestrator)
            {
                string op = (q.OrchestratorPlanner ?? "").Trim();
                if (op.StartsWith("gemini-pro-orchestrator", StringComparison.OrdinalIgnoreCase) || op.StartsWith("orchestrator:", StringComparison.OrdinalIgnoreCase))
                {
                    q.Model = op;
                }
                else if (op.Length > 0)
                {
                    q.Model = "orchestrator:" + op;
                }
                else
                {
                    q.Model = "orchestrator";
                }
            }
            q.DurSec = (int)Math.Round(q.Dur);
            q.EndTs = Iso(q.Last);
            q.ModelTokensJson = SerializeModelTokens(q.ModelTokens);
        }

        static string FlattenText(object content)
        {
            string s = content as string;
            if (s != null) { return s; }
            IEnumerable list = content as IEnumerable;
            if (list == null) { return ""; }
            StringBuilder sb = new StringBuilder();
            foreach (object item in list)
            {
                Dictionary<string, object> b = D(item);
                if (b != null && S(b, "type") == "text") { sb.Append(S(b, "text")).Append('\n'); }
            }
            return sb.ToString();
        }

        // 사람이 보낸 질문인가. auto: 예약 작업 · 깨우기 · /loop · 다른 세션 메시지(peer)로 이어진 구간이라는 표시.
        static bool IsQuestion(Dictionary<string, object> o, string trimmed, bool hasImage, out bool auto)
        {
            auto = false;
            Dictionary<string, object> origin = D(V(o, "origin"));
            string okind = S(origin, "kind");
            string turnOrigin = S(o, "turnOrigin");
            if (trimmed.StartsWith("<scheduled-task", StringComparison.Ordinal)) { auto = true; return true; }
            if (V(o, "wakeupSource") != null || turnOrigin == "scheduled") { auto = true; return false; }
            if (trimmed.Contains("<command-name>/loop</command-name>")) { auto = true; }
            if (trimmed.StartsWith("[Request interrupted by user", StringComparison.Ordinal)) { return false; }
            if (okind != null)
            {
                if (okind == "human") { return true; }
                if (okind == "peer")
                {
                    if (B(origin, "handback")) { return false; }
                    auto = true;
                    return true;
                }
                return false;
            }
            if (turnOrigin != null)
            {
                if (turnOrigin == "peer")
                {
                    if (trimmed.StartsWith("<agent-message", StringComparison.Ordinal) ||
                        trimmed.IndexOf("[Subagent hand-back]", StringComparison.Ordinal) >= 0)
                    {
                        return false;
                    }
                    auto = true;
                    return true;
                }
                return !(turnOrigin == "task_notification" || turnOrigin == "host_synthetic");
            }
            foreach (string p in NotQuestionPrefix) { if (trimmed.StartsWith(p, StringComparison.Ordinal)) { return false; } }
            if (trimmed.Length == 0 && !hasImage) { return false; }
            return true;
        }

        void Process(Dictionary<string, object> o, long offset)
        {
            string type = S(o, "type");
            if (type != "user" && type != "assistant") { return; }
            if (B(o, "isSidechain")) { return; }
            DateTime ts;
            if (!DateTime.TryParse(S(o, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out ts)) { return; }
            Dictionary<string, object> msg = D(V(o, "message"));
            if (msg == null) { return; }
            object content = V(msg, "content");

            if (type == "assistant")
            {
                string model = S(msg, "model");
                if (string.IsNullOrEmpty(model) || model == "<synthetic>" || B(o, "isApiErrorMessage")) { Touch(ts); return; }
                if (cur == null) { Start(ts, offset, "", pendingAuto, S(o, "cwd")); }
                Touch(ts);
                string id = S(msg, "id") ?? S(o, "uuid") ?? cur.Usage.Count.ToString();
                Dictionary<string, object> usage = D(V(msg, "usage"));
                long cc = N(usage, "cache_creation_input_tokens");
                Dictionary<string, object> ccd = D(V(usage, "cache_creation"));
                long cc1h = N(ccd, "ephemeral_1h_input_tokens");
                if (cc == 0 && ccd != null)
                {
                    cc = N(ccd, "ephemeral_5m_input_tokens") + cc1h;
                }
                long[] now = new long[] { N(usage, "input_tokens"), cc, N(usage, "cache_read_input_tokens"), N(usage, "output_tokens"), cc1h };
                long[] had;
                if (cur.Usage.TryGetValue(id, out had)) { for (int i = 0; i < 5; i++) { if (now[i] > had[i]) { had[i] = now[i]; } } }
                else
                {
                    cur.Usage[id] = now;
                    cur.UsageModel[id] = model;
                    int c; cur.Models.TryGetValue(model, out c); cur.Models[model] = c + 1;
                    // 노력 단계: 이번 턴만 다르게 준 perTurnEffort 가 있으면 그것, 없으면 그 줄의 effort(Claude Code 2.1.x 의 대화 기록)
                    string effort = S(o, "perTurnEffort");
                    if (string.IsNullOrEmpty(effort)) { effort = S(o, "effort"); }
                    if (!string.IsNullOrEmpty(effort)) { effort = effort.Trim().ToLowerInvariant(); int ec; cur.Efforts.TryGetValue(effort, out ec); cur.Efforts[effort] = ec + 1; }
                }
                long[] fin = cur.Usage[id];
                long ctxNow = fin[0] + fin[1] + fin[2];
                if (ctxNow > cur.CtxTokens) { cur.CtxTokens = ctxNow; cur.CtxModel = model; }
                IEnumerable blocks = (content is string) ? null : content as IEnumerable;
                if (blocks != null)
                {
                    foreach (object item in blocks)
                    {
                        Dictionary<string, object> b = D(item);
                        if (b == null || S(b, "type") != "tool_use") { continue; }
                        cur.HasTool = true;
                        string name = S(b, "name");
                        if (name == "Bash" || name == "PowerShell")
                        {
                            string cmd = S(D(V(b, "input")), "command");
                            string tid = S(b, "id");
                            if (cmd != null && tid != null && IsSubmitTaskCommand(cmd)) { submitCalls.Add(tid); }
                        }
                    }
                }
                return;
            }

            // user
            bool hasImage = false, hasToolResult = false;
            IEnumerable ublocks = (content is string) ? null : content as IEnumerable;
            if (ublocks != null)
            {
                foreach (object item in ublocks)
                {
                    Dictionary<string, object> b = D(item);
                    if (b == null) { continue; }
                    string bt = S(b, "type");
                    if (bt == "image") { hasImage = true; }
                    if (bt != "tool_result") { continue; }
                    hasToolResult = true;
                    string tid = S(b, "tool_use_id");
                    if (cur == null || tid == null || !submitCalls.Contains(tid)) { continue; }
                    foreach (Match m in Submitted.Matches(FlattenText(V(b, "content")).Replace("\r", "")))
                    {
                        string task = m.Groups[1].Value;
                        if (!cur.TaskIds.Contains(task)) { cur.TaskIds.Add(task); }
                    }
                }
            }
            if (hasToolResult || B(o, "isMeta") || B(o, "isCompactSummary")) { Touch(ts); return; }
            string text = FlattenText(content);
            bool auto;
            if (IsQuestion(o, text.TrimStart(), hasImage, out auto))
            {
                string previewSrc = text;
                string originBody = S(D(V(o, "origin")), "body");
                if (!string.IsNullOrWhiteSpace(originBody))
                {
                    previewSrc = originBody;
                }
                else
                {
                    Match csm = CrossSessionMsg.Match(text);
                    if (csm.Success) { previewSrc = csm.Groups[1].Value; }
                }
                Start(ts, offset, MakePreview(previewSrc, hasImage), auto, S(o, "cwd"));
                return;
            }
            if (auto) { if (cur != null) { cur.Auto = true; } else { pendingAuto = true; } }
            Touch(ts);
        }

        // 파일을 offset(줄의 시작)부터 읽어 질문들을 돌려준다. 끝이 줄바꿈으로 닫히지 않은 마지막 줄은 다음에 읽는다.
        public static ScanResult ScanFile(string path, long offset)
        {
            Scanner sc = new Scanner();
            JavaScriptSerializer js = new JavaScriptSerializer();
            js.MaxJsonLength = int.MaxValue;
            js.RecursionLimit = 512;
            long lineStart = offset;
            using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (offset > fs.Length) { offset = 0; lineStart = 0; }
                fs.Seek(offset, SeekOrigin.Begin);
                byte[] buf = new byte[1 << 20];
                MemoryStream line = new MemoryStream();
                long pos = offset;
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    int start = 0;
                    for (int i = 0; i < n; i++)
                    {
                        if (buf[i] != 10) { continue; }
                        line.Write(buf, start, i - start);
                        if (line.Length > 2)
                        {
                            string text = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length);
                            if (text.IndexOf("\"type\":\"user\"", StringComparison.Ordinal) >= 0 || text.IndexOf("\"type\":\"assistant\"", StringComparison.Ordinal) >= 0)
                            {
                                try
                                {
                                    Dictionary<string, object> o = D(js.DeserializeObject(text));
                                    if (o != null) { sc.Process(o, lineStart); }
                                }
                                catch { }
                            }
                        }
                        line.SetLength(0);
                        start = i + 1;
                        lineStart = pos + i + 1;
                    }
                    line.Write(buf, start, n - start);
                    pos += n;
                }
            }
            foreach (Question q in sc.result.Questions) { Finish(q); }
            int count = sc.result.Questions.Count;
            sc.result.NextOffset = count > 0 ? sc.result.Questions[count - 1].Offset : lineStart;
            return sc.result;
        }

        static string ParseAgyProject(string content, string defaultProject)
        {
            if (!string.IsNullOrEmpty(defaultProject)) { return defaultProject; }
            if (string.IsNullOrEmpty(content)) { return ""; }
            Match ui = AgUserInfo.Match(content);
            if (!ui.Success) { return ""; }
            string block = ui.Groups[1].Value.Replace("\r", "");
            Match cw = AgCmdWorkDir.Match(block);
            if (cw.Success) { return cw.Groups[1].Value.Trim(); }
            Match ws = AgActiveWs.Match(block);
            if (ws.Success) { return ws.Groups[1].Value.Trim(); }
            return "";
        }

        static bool HasAgyMedia(Dictionary<string, object> o, string rawContent)
        {
            IEnumerable med = V(o, "media") as IEnumerable;
            if (med != null) { foreach (object _m in med) { return true; } }
            IEnumerable imgs = V(o, "images") as IEnumerable;
            if (imgs != null) { foreach (object _im in imgs) { return true; } }
            if (!string.IsNullOrEmpty(rawContent))
            {
                if (rawContent.IndexOf("<image", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    rawContent.IndexOf("[Image", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    rawContent.IndexOf("image_url", StringComparison.OrdinalIgnoreCase) >= 0) { return true; }
            }
            return false;
        }

        static string UnwrapCommandLine(string raw, JavaScriptSerializer js)
        {
            if (string.IsNullOrEmpty(raw)) { return ""; }
            if (raw.Length >= 2 && raw[0] == '"' && raw[raw.Length - 1] == '"' && js != null)
            {
                try
                {
                    string unwrapped = js.Deserialize<string>(raw);
                    if (unwrapped != null) { return unwrapped; }
                }
                catch { }
            }
            return raw;
        }

        static List<string> SplitShellStatements(string s)
        {
            List<string> list = new List<string>();
            int start = 0;
            bool inSingle = false;
            bool inDouble = false;
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (c == '\\' && inDouble && i + 1 < s.Length && (s[i + 1] == '"' || s[i + 1] == '\\'))
                {
                    i++;
                    continue;
                }
                if (c == '\'' && !inDouble) { inSingle = !inSingle; continue; }
                if (c == '"' && !inSingle) { inDouble = !inDouble; continue; }
                if (!inSingle && !inDouble)
                {
                    bool isSep = (c == '\r' || c == '\n' || c == ';' || c == '|')
                        || (c == '&' && (i == 0 || s[i - 1] != '>'));
                    if (isSep)
                    {
                        if (i > start)
                        {
                            string part = s.Substring(start, i - start).Trim();
                            if (part.Length > 0) { list.Add(part); }
                        }
                        start = i + 1;
                    }
                }
            }
            if (start < s.Length)
            {
                string tail = s.Substring(start).Trim();
                if (tail.Length > 0) { list.Add(tail); }
            }
            return list;
        }

        static bool ReadShellToken(string s, int pos, out string token, out int nextPos)
        {
            int len = s.Length;
            while (pos < len && char.IsWhiteSpace(s[pos])) { pos++; }
            if (pos >= len) { token = ""; nextPos = pos; return false; }
            StringBuilder sb = new StringBuilder();
            bool inSingle = false;
            bool inDouble = false;
            while (pos < len)
            {
                char c = s[pos];
                if (!inSingle && !inDouble && char.IsWhiteSpace(c)) { break; }
                if (c == '\\' && inDouble && pos + 1 < len && (s[pos + 1] == '"' || s[pos + 1] == '\\'))
                {
                    sb.Append(s[pos + 1]);
                    pos += 2;
                    continue;
                }
                if (c == '\'' && !inDouble) { inSingle = !inSingle; pos++; continue; }
                if (c == '"' && !inSingle) { inDouble = !inDouble; pos++; continue; }
                sb.Append(c);
                pos++;
            }
            token = sb.ToString();
            nextPos = pos;
            return true;
        }

        static string ExtractExactVarName(string token)
        {
            Match m = VarRefExactRx.Match(token);
            if (!m.Success) { return null; }
            return m.Groups[1].Success ? m.Groups[1].Value : m.Groups[2].Value;
        }

        public static bool IsSubmitTaskCommand(string cmdLine)
        {
            if (string.IsNullOrEmpty(cmdLine)) { return false; }
            if (cmdLine.IndexOf("submit-task.ps1", StringComparison.OrdinalIgnoreCase) < 0) { return false; }

            HashSet<string> submitVars = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            HashSet<string> psVars = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            List<string> stmts = SplitShellStatements(cmdLine);

            for (int si = 0; si < stmts.Count; si++)
            {
                string stmt = stmts[si];
                for (Match pre = StmtPrefixRx.Match(stmt); pre.Success && pre.Length > 0; pre = StmtPrefixRx.Match(stmt))
                {
                    stmt = stmt.Substring(pre.Length);
                }
                // PowerShell 변수 대입: $s = "..."
                Match pm = PsAssignRx.Match(stmt);
                if (pm.Success)
                {
                    string vName = pm.Groups[1].Value;
                    string vVal = pm.Groups[2].Value;
                    if (SubmitTaskFileRx.IsMatch(vVal)) { submitVars.Add(vName); }
                    if (PsVarValueRx.IsMatch(vVal)) { psVars.Add(vName); }
                    continue;
                }

                int pos = 0;
                string head;
                int nextPos;
                if (!ReadShellToken(stmt, pos, out head, out nextPos)) { continue; }

                // PowerShell dot-source 연산자(.) 또는 bash export/local/readonly 접두 처리
                if (head == "." || head == "export" || head == "local" || head == "readonly")
                {
                    if (!ReadShellToken(stmt, nextPos, out head, out nextPos)) { continue; }
                }

                // bash 변수 대입(이름=값) 처리: 단독 대입이면 기록 후 다음 문장으로, 뒤에 명령이 있으면 실행 위치로 이어서 확인
                bool onlyAssign = false;
                while (true)
                {
                    Match bm = BashAssignTokenRx.Match(head);
                    if (!bm.Success) { break; }
                    string bName = bm.Groups[1].Value;
                    string bVal = bm.Groups[2].Value;
                    if (SubmitTaskFileRx.IsMatch(bVal)) { submitVars.Add(bName); }
                    if (PsVarValueRx.IsMatch(bVal)) { psVars.Add(bName); }
                    if (!ReadShellToken(stmt, nextPos, out head, out nextPos))
                    {
                        onlyAssign = true;
                        break;
                    }
                }
                if (onlyAssign) { continue; }

                // 1) 실행 위치가 submit-task.ps1 직접 호출
                if (SubmitTaskDirectHeadRx.IsMatch(head)) { return true; }

                // 2) 실행 위치가 submit-task.ps1 경로를 담은 변수($s, ${s})
                string headVar = ExtractExactVarName(head);
                if (headVar != null && submitVars.Contains(headVar)) { return true; }

                // 3) 실행 위치가 powershell/pwsh 직접 호출 또는 powershell/pwsh 를 담은 변수($P, ${P})
                bool isPsHead = PsDirectHeadRx.IsMatch(head) || (headVar != null && psVars.Contains(headVar));
                if (isPsHead)
                {
                    string rest = nextPos < stmt.Length ? stmt.Substring(nextPos) : "";
                    if (SubmitTaskFileRx.IsMatch(rest)) { return true; }
                    if (submitVars.Count > 0)
                    {
                        MatchCollection vm = VarRefAnyRx.Matches(rest);
                        for (int vi = 0; vi < vm.Count; vi++)
                        {
                            string vn = vm[vi].Groups[1].Success ? vm[vi].Groups[1].Value : vm[vi].Groups[2].Value;
                            if (submitVars.Contains(vn)) { return true; }
                        }
                    }
                }
            }
            return false;
        }

        static bool IsReadFileOutput(string content)
        {
            if (string.IsNullOrEmpty(content)) { return false; }
            string head = content.Length > 512 ? content.Substring(0, 512) : content;
            return ReadFileHeaderRx.IsMatch(head);
        }

        static bool IsOrchestratorHintModel(string m)
        {
            return string.IsNullOrEmpty(m) || m.StartsWith("gemini-pro-orchestrator", StringComparison.OrdinalIgnoreCase);
        }

        static bool AllModelsMatchPlanner(Question q, string planner)
        {
            if (q.Models.Count == 0 || string.IsNullOrEmpty(planner)) { return false; }
            if (planner.StartsWith("gemini-pro-orchestrator", StringComparison.OrdinalIgnoreCase)) { return false; }
            foreach (string mk in q.Models.Keys)
            {
                if (!string.Equals(mk, planner, StringComparison.OrdinalIgnoreCase)) { return false; }
            }
            return true;
        }

        public static ScanResult ScanAgyFile(string path, long startOffset, string defaultProject)
        {
            return ScanAgyFile(path, startOffset, defaultProject, "");
        }

        public static ScanResult ScanAgyFile(string path, long startOffset, string defaultProject, string initOrchPlanner)
        {
            Scanner sc = new Scanner();
            JavaScriptSerializer js = new JavaScriptSerializer();
            js.MaxJsonLength = int.MaxValue;
            js.RecursionLimit = 512;
            long lineStart = startOffset;
            bool checkFirst = (startOffset == 0);
            DateTime lastQTs = DateTime.MinValue;
            bool curHadSubmitCmd = false;
            bool curHadBgSubmit = false;
            bool curPlanModeOff = false;
            string curLastModel = "";

            using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (startOffset > fs.Length) { startOffset = 0; lineStart = 0; checkFirst = true; }
                fs.Seek(startOffset, SeekOrigin.Begin);
                byte[] buf = new byte[1 << 20];
                MemoryStream line = new MemoryStream();
                long pos = startOffset;
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    int start = 0;
                    for (int i = 0; i < n; i++)
                    {
                        if (buf[i] != 10) { continue; }
                        line.Write(buf, start, i - start);
                        if (line.Length > 2)
                        {
                            string text = Encoding.UTF8.GetString(line.GetBuffer(), 0, (int)line.Length).Trim();
                            if (text.Length > 0)
                            {
                                Dictionary<string, object> o = null;
                                try { o = D(js.DeserializeObject(text)); } catch { o = null; }
                                if (checkFirst)
                                {
                                    checkFirst = false;
                                    if (o == null || S(o, "type") != "USER_INPUT" || S(o, "source") != "USER_EXPLICIT")
                                    {
                                        sc.result.NextOffset = fs.Length;
                                        return sc.result;
                                    }
                                }
                                if (o != null)
                                {
                                    string t = S(o, "type");
                                    string tsStr = S(o, "created_at") ?? S(o, "timestamp");
                                    DateTime ts;
                                    if (DateTime.TryParse(tsStr, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out ts))
                                    {
                                        if (t == "USER_INPUT" && S(o, "source") == "USER_EXPLICIT")
                                        {
                                            if (lastQTs != DateTime.MinValue && ts <= lastQTs) { ts = lastQTs.AddMilliseconds(1); }
                                            lastQTs = ts;
                                            string rawContent = S(o, "content") ?? "";
                                            Match rm = AgUserReq.Match(rawContent);
                                            string reqText = rm.Success ? rm.Groups[1].Value : AgStripMeta.Replace(rawContent, " ");
                                            if (sc.result.Questions.Count == 0)
                                            {
                                                string trimmedReq = (reqText ?? "").TrimStart();
                                                if (AgWatcherGoal.IsMatch(trimmedReq) || AgWatcherPrompt.IsMatch(trimmedReq))
                                                {
                                                    sc.result.IsDelegationWatcher = true;
                                                }
                                            }
                                            bool hasMedia = HasAgyMedia(o, rawContent);
                                            string proj = ParseAgyProject(rawContent, defaultProject);
                                            sc.Start(ts, lineStart, MakePreview(reqText, hasMedia), false, proj);
                                            curHadSubmitCmd = false;
                                            curHadBgSubmit = false;
                                            curPlanModeOff = false;
                                            curLastModel = "";

                                            string lastTarget = "";
                                            foreach (Match sb in AgSettingsBlock.Matches(rawContent))
                                            {
                                                foreach (Match sm in AgModelSetting.Matches(sb.Groups[1].Value))
                                                {
                                                    string tgt = sm.Groups[1].Value.Trim();
                                                    if (tgt.Length > 0)
                                                    {
                                                        sc.cur.HadModelSettingChange = true;
                                                        lastTarget = tgt;
                                                    }
                                                }
                                            }
                                            if (lastTarget.StartsWith("Orchestrator", StringComparison.OrdinalIgnoreCase))
                                            {
                                                sc.cur.IsOrchestrator = true;
                                                if (lastTarget.IndexOf("Neon", StringComparison.OrdinalIgnoreCase) >= 0)
                                                {
                                                    sc.cur.OrchestratorPlanner = "gemini-pro-orchestrator-neon";
                                                }
                                                else if (lastTarget.IndexOf("Carbon", StringComparison.OrdinalIgnoreCase) >= 0)
                                                {
                                                    sc.cur.OrchestratorPlanner = "gemini-pro-orchestrator";
                                                }
                                                else if (lastTarget.IndexOf("Argon", StringComparison.OrdinalIgnoreCase) >= 0)
                                                {
                                                    sc.cur.OrchestratorPlanner = "gemini-pro-orchestrator-argon";
                                                }
                                            }
                                        }
                                        else if (t == "PLANNER_RESPONSE" && sc.cur != null)
                                        {
                                            sc.Touch(ts);
                                            curHadSubmitCmd = false;
                                            string model = S(o, "model") ?? "";
                                            long inp = N(o, "input_tokens");
                                            long cr = N(o, "cache_read_tokens");
                                            long outp = N(o, "output_tokens");
                                            sc.cur.Calls++;
                                            sc.cur.In += inp;
                                            sc.cur.Cr += cr;
                                            sc.cur.Out += outp;
                                            AddModelTokens(sc.cur.ModelTokens, model, inp, cr, outp, 1);
                                            if (!string.IsNullOrEmpty(model))
                                            {
                                                curLastModel = model;
                                                if (string.IsNullOrEmpty(sc.cur.FirstModel)) { sc.cur.FirstModel = model; }
                                                if (sc.cur.IsOrchestrator && !curPlanModeOff && IsOrchestratorHintModel(sc.cur.OrchestratorPlanner))
                                                {
                                                    sc.cur.OrchestratorPlanner = model;
                                                }
                                                int mc; sc.cur.Models.TryGetValue(model, out mc); sc.cur.Models[model] = mc + 1;
                                            }
                                            long ctxNow = inp + cr;
                                            if (ctxNow > sc.cur.CtxTokens) { sc.cur.CtxTokens = ctxNow; sc.cur.CtxModel = model; }
                                            IEnumerable tcs = V(o, "tool_calls") as IEnumerable;
                                            if (tcs != null)
                                            {
                                                foreach (object tcObj in tcs)
                                                {
                                                    sc.cur.HasTool = true;
                                                    Dictionary<string, object> tc = D(tcObj);
                                                    if (tc != null)
                                                    {
                                                        string tcName = S(tc, "name") ?? "";
                                                        if (tcName == "exit_plan_mode")
                                                        {
                                                            sc.cur.IsOrchestrator = true;
                                                            curPlanModeOff = true;
                                                            if (!string.IsNullOrEmpty(model)) { sc.cur.OrchestratorPlanner = model; }
                                                        }
                                                        else if (tcName == "enter_plan_mode")
                                                        {
                                                            sc.cur.IsOrchestrator = true;
                                                        }
                                                        else if (tcName == "edit_file" && !curPlanModeOff && !sc.cur.IsOrchestrator)
                                                        {
                                                            sc.cur.HadDirectEditWithoutPlanExit = true;
                                                        }
                                                        else if (tcName == "run_command")
                                                        {
                                                            string cmdLine = S(D(V(tc, "args")), "CommandLine");
                                                            if (cmdLine != null && IsSubmitTaskCommand(UnwrapCommandLine(cmdLine, js)))
                                                            {
                                                                curHadSubmitCmd = true;
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                        else if ((t == "GENERIC" || t == "SYSTEM_MESSAGE") && sc.cur != null)
                                        {
                                            sc.Touch(ts);
                                            string sysContent = S(o, "content") ?? "";
                                            if (t == "SYSTEM_MESSAGE")
                                            {
                                                if (sysContent.IndexOf("Plan mode is off: this turn runs on the execution model", StringComparison.Ordinal) >= 0)
                                                {
                                                    sc.cur.IsOrchestrator = true;
                                                    curPlanModeOff = true;
                                                    if (IsOrchestratorHintModel(sc.cur.OrchestratorPlanner))
                                                    {
                                                        string pm = !string.IsNullOrEmpty(sc.cur.FirstModel) ? sc.cur.FirstModel : curLastModel;
                                                        if (!string.IsNullOrEmpty(pm)) { sc.cur.OrchestratorPlanner = pm; }
                                                    }
                                                }
                                                else if (sysContent.IndexOf("[plan review] Plan mode is on: this turn runs on the planning model", StringComparison.Ordinal) >= 0)
                                                {
                                                    sc.cur.IsOrchestrator = true;
                                                    curPlanModeOff = false;
                                                }
                                            }
                                            if (t == "GENERIC" && curHadSubmitCmd)
                                            {
                                                if (sysContent.IndexOf("Tool is running as a background task", StringComparison.Ordinal) >= 0)
                                                {
                                                    curHadBgSubmit = true;
                                                }
                                                if (!IsReadFileOutput(sysContent))
                                                {
                                                    foreach (Match sm in AgSubmitted.Matches(sysContent.Replace("\r", "")))
                                                    {
                                                        string tid = sm.Groups[1].Value;
                                                        if (!sc.cur.TaskIds.Contains(tid)) { sc.cur.TaskIds.Add(tid); }
                                                    }
                                                }
                                            }
                                            else if (t == "SYSTEM_MESSAGE" && curHadBgSubmit)
                                            {
                                                foreach (Match sm in AgSubmitted.Matches(sysContent.Replace("\r", "")))
                                                {
                                                    string tid = sm.Groups[1].Value;
                                                    if (!sc.cur.TaskIds.Contains(tid)) { sc.cur.TaskIds.Add(tid); }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        line.SetLength(0);
                        start = i + 1;
                        lineStart = pos + i + 1;
                    }
                    line.Write(buf, start, n - start);
                    pos += n;
                }
            }

            // Forward pass: propagate active Orchestrator planner across pure-question/read-only turns
            string activePlanner = (initOrchPlanner ?? "").Trim();
            for (int i = 0; i < sc.result.Questions.Count; i++)
            {
                Question q = sc.result.Questions[i];
                if (q.HadModelSettingChange && !q.IsOrchestrator)
                {
                    activePlanner = "";
                }
                if (q.IsOrchestrator)
                {
                    if (!IsOrchestratorHintModel(q.OrchestratorPlanner))
                    {
                        activePlanner = q.OrchestratorPlanner;
                    }
                    else if (!string.IsNullOrEmpty(activePlanner))
                    {
                        q.OrchestratorPlanner = activePlanner;
                    }
                }
                else if (!string.IsNullOrEmpty(activePlanner))
                {
                    if (!q.HadDirectEditWithoutPlanExit && AllModelsMatchPlanner(q, activePlanner))
                    {
                        q.IsOrchestrator = true;
                        q.OrchestratorPlanner = activePlanner;
                    }
                    else
                    {
                        activePlanner = "";
                    }
                }
            }

            // Backward pass: propagate Orchestrator planner back within the same settings segment
            string backPlanner = "";
            for (int i = sc.result.Questions.Count - 1; i >= 0; i--)
            {
                Question q = sc.result.Questions[i];
                if (q.IsOrchestrator)
                {
                    backPlanner = !IsOrchestratorHintModel(q.OrchestratorPlanner) ? q.OrchestratorPlanner : "";
                    if (q.HadModelSettingChange) { backPlanner = ""; }
                }
                else if (!string.IsNullOrEmpty(backPlanner))
                {
                    if (!q.HadModelSettingChange && !q.HadDirectEditWithoutPlanExit && AllModelsMatchPlanner(q, backPlanner))
                    {
                        q.IsOrchestrator = true;
                        q.OrchestratorPlanner = backPlanner;
                    }
                    else
                    {
                        backPlanner = "";
                    }
                }
            }

            foreach (Question q in sc.result.Questions) { Finish(q); }
            int count = sc.result.Questions.Count;
            sc.result.NextOffset = count > 0 ? sc.result.Questions[count - 1].Offset : lineStart;
            return sc.result;
        }

        public static SubagentScanResult ScanAgySubagentFile(string path)
        {
            SubagentScanResult res = new SubagentScanResult();
            JavaScriptSerializer js = new JavaScriptSerializer();
            js.MaxJsonLength = int.MaxValue;
            js.RecursionLimit = 512;
            DateTime firstDt = DateTime.MaxValue;
            DateTime lastDt = DateTime.MinValue;
            bool curHadSubmitCmd = false;
            bool curHadBgSubmit = false;

            Action<MemoryStream> processLine = (ln) =>
            {
                if (ln.Length <= 2) { return; }
                string text = Encoding.UTF8.GetString(ln.GetBuffer(), 0, (int)ln.Length).Trim();
                if (text.Length == 0) { return; }
                bool maybeInteresting =
                    text.IndexOf("PLANNER_RESPONSE", StringComparison.Ordinal) >= 0 ||
                    text.IndexOf("USER_INPUT", StringComparison.Ordinal) >= 0 ||
                    (curHadSubmitCmd && text.IndexOf("GENERIC", StringComparison.Ordinal) >= 0) ||
                    (curHadBgSubmit && text.IndexOf("SYSTEM_MESSAGE", StringComparison.Ordinal) >= 0);
                if (!maybeInteresting) { return; }

                Dictionary<string, object> o = null;
                try { o = D(js.DeserializeObject(text)); } catch { o = null; }
                if (o == null) { return; }

                string otype = S(o, "type");
                string tsStr = S(o, "created_at") ?? S(o, "timestamp");
                DateTime ts;
                bool hasTs = DateTime.TryParse(tsStr, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out ts);

                if (otype == "USER_INPUT")
                {
                    if (hasTs)
                    {
                        if (ts < firstDt) { firstDt = ts; }
                        if (ts > lastDt) { lastDt = ts; }
                    }
                    curHadSubmitCmd = false;
                    curHadBgSubmit = false;
                }
                else if (otype == "PLANNER_RESPONSE")
                {
                    curHadSubmitCmd = false;
                    if (hasTs)
                    {
                        if (ts < firstDt) { firstDt = ts; }
                        if (ts > lastDt) { lastDt = ts; }
                    }
                    string model = S(o, "model") ?? "";
                    long inp = N(o, "input_tokens");
                    long cr = N(o, "cache_read_tokens");
                    long outp = N(o, "output_tokens");
                    if (inp > 0 || cr > 0 || outp > 0)
                    {
                        res.Calls++;
                        res.In += inp;
                        res.Cr += cr;
                        res.Out += outp;
                        AddModelTokens(res.ModelTokens, model, inp, cr, outp, 1);
                    }
                    IEnumerable tcs = V(o, "tool_calls") as IEnumerable;
                    if (tcs != null)
                    {
                        foreach (object tcObj in tcs)
                        {
                            Dictionary<string, object> tc = D(tcObj);
                            if (tc != null && S(tc, "name") == "run_command")
                            {
                                string cmdLine = S(D(V(tc, "args")), "CommandLine");
                                if (cmdLine != null && IsSubmitTaskCommand(UnwrapCommandLine(cmdLine, js)))
                                {
                                    curHadSubmitCmd = true;
                                }
                            }
                        }
                    }
                }
                else if (otype == "GENERIC" && curHadSubmitCmd)
                {
                    string content = S(o, "content") ?? "";
                    if (content.IndexOf("Tool is running as a background task", StringComparison.Ordinal) >= 0)
                    {
                        curHadBgSubmit = true;
                    }
                    if (!IsReadFileOutput(content))
                    {
                        foreach (Match sm in AgSubmitted.Matches(content.Replace("\r", "")))
                        {
                            string tid = sm.Groups[1].Value;
                            if (!res.TaskIds.Contains(tid)) { res.TaskIds.Add(tid); }
                            if (hasTs)
                            {
                                if (ts < firstDt) { firstDt = ts; }
                                if (ts > lastDt) { lastDt = ts; }
                            }
                        }
                    }
                }
                else if (otype == "SYSTEM_MESSAGE" && curHadBgSubmit)
                {
                    string content = S(o, "content") ?? "";
                    foreach (Match sm in AgSubmitted.Matches(content.Replace("\r", "")))
                    {
                        string tid = sm.Groups[1].Value;
                        if (!res.TaskIds.Contains(tid)) { res.TaskIds.Add(tid); }
                        if (hasTs)
                        {
                            if (ts < firstDt) { firstDt = ts; }
                            if (ts > lastDt) { lastDt = ts; }
                        }
                    }
                }
            };

            using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                byte[] buf = new byte[1 << 20];
                MemoryStream line = new MemoryStream();
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    int start = 0;
                    for (int i = 0; i < n; i++)
                    {
                        if (buf[i] != 10) { continue; }
                        line.Write(buf, start, i - start);
                        processLine(line);
                        line.SetLength(0);
                        start = i + 1;
                    }
                    line.Write(buf, start, n - start);
                }
                processLine(line);
            }
            if (firstDt != DateTime.MaxValue) { res.FirstTs = Iso(firstDt); }
            if (lastDt != DateTime.MinValue) { res.LastTs = Iso(lastDt); }
            return res;
        }

        public static SubagentScanResult ScanClaudeSubagentFile(string path)
        {
            SubagentScanResult res = new SubagentScanResult();
            JavaScriptSerializer js = new JavaScriptSerializer();
            js.MaxJsonLength = int.MaxValue;
            js.RecursionLimit = 512;
            DateTime firstDt = DateTime.MaxValue;
            DateTime lastDt = DateTime.MinValue;
            Dictionary<string, long[]> usageMap = new Dictionary<string, long[]>();
            Dictionary<string, string> modelMap = new Dictionary<string, string>();
            HashSet<string> submitCalls = new HashSet<string>();

            Action<MemoryStream> processLine = (ln) =>
            {
                if (ln.Length <= 2) { return; }
                string text = Encoding.UTF8.GetString(ln.GetBuffer(), 0, (int)ln.Length);
                bool isAsst = text.IndexOf("\"assistant\"", StringComparison.Ordinal) >= 0 &&
                    (text.IndexOf("\"usage\"", StringComparison.Ordinal) >= 0 || text.IndexOf("submit-task", StringComparison.OrdinalIgnoreCase) >= 0);
                bool isUser = text.IndexOf("\"user\"", StringComparison.Ordinal) >= 0 &&
                    (firstDt == DateTime.MaxValue || (submitCalls.Count > 0 && text.IndexOf("\"tool_result\"", StringComparison.Ordinal) >= 0));
                if (!isAsst && !isUser) { return; }

                Dictionary<string, object> o = null;
                try { o = D(js.DeserializeObject(text)); } catch { o = null; }
                if (o == null) { return; }

                string otype = S(o, "type");
                if (otype == "assistant" && !B(o, "isApiErrorMessage"))
                {
                    Dictionary<string, object> msg = D(V(o, "message"));
                    if (msg != null)
                    {
                        DateTime ts;
                        bool hasTs = DateTime.TryParse(S(o, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out ts);
                        string model = S(msg, "model");
                        Dictionary<string, object> usage = D(V(msg, "usage"));
                        if (!string.IsNullOrEmpty(model) && model != "<synthetic>" && usage != null)
                        {
                            if (hasTs)
                            {
                                if (ts < firstDt) { firstDt = ts; }
                                if (ts > lastDt) { lastDt = ts; }
                            }
                            string id = S(msg, "id") ?? S(o, "uuid") ?? usageMap.Count.ToString();
                            long cc = N(usage, "cache_creation_input_tokens");
                            Dictionary<string, object> ccd = D(V(usage, "cache_creation"));
                            long cc1h = N(ccd, "ephemeral_1h_input_tokens");
                            if (cc == 0 && ccd != null) { cc = N(ccd, "ephemeral_5m_input_tokens") + cc1h; }
                            long[] now = new long[] { N(usage, "input_tokens"), cc, N(usage, "cache_read_input_tokens"), N(usage, "output_tokens"), cc1h };
                            long[] had;
                            if (usageMap.TryGetValue(id, out had))
                            {
                                for (int k = 0; k < 5; k++) { if (now[k] > had[k]) { had[k] = now[k]; } }
                            }
                            else
                            {
                                usageMap[id] = now;
                                modelMap[id] = model;
                            }
                        }
                        object content = V(msg, "content");
                        IEnumerable blocks = (content is string) ? null : content as IEnumerable;
                        if (blocks != null)
                        {
                            foreach (object item in blocks)
                            {
                                Dictionary<string, object> b = D(item);
                                if (b == null || S(b, "type") != "tool_use") { continue; }
                                string name = S(b, "name");
                                if (name == "Bash" || name == "PowerShell")
                                {
                                    string cmd = S(D(V(b, "input")), "command");
                                    string tid = S(b, "id");
                                    if (cmd != null && tid != null && IsSubmitTaskCommand(cmd))
                                    {
                                        submitCalls.Add(tid);
                                        if (hasTs)
                                        {
                                            if (ts < firstDt) { firstDt = ts; }
                                            if (ts > lastDt) { lastDt = ts; }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                else if (otype == "user")
                {
                    DateTime ts;
                    bool hasTs = DateTime.TryParse(S(o, "timestamp"), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out ts);
                    if (hasTs && firstDt == DateTime.MaxValue)
                    {
                        firstDt = ts;
                        if (ts > lastDt) { lastDt = ts; }
                    }
                    if (submitCalls.Count > 0)
                    {
                        Dictionary<string, object> msg = D(V(o, "message"));
                        object content = msg != null ? V(msg, "content") : null;
                        IEnumerable ublocks = (content is string) ? null : content as IEnumerable;
                        if (ublocks != null)
                        {
                            foreach (object item in ublocks)
                            {
                                Dictionary<string, object> b = D(item);
                                if (b == null || S(b, "type") != "tool_result") { continue; }
                                string tid = S(b, "tool_use_id");
                                if (tid == null || !submitCalls.Contains(tid)) { continue; }
                                foreach (Match m in Submitted.Matches(FlattenText(V(b, "content")).Replace("\r", "")))
                                {
                                    string task = m.Groups[1].Value;
                                    if (!res.TaskIds.Contains(task)) { res.TaskIds.Add(task); }
                                    if (hasTs)
                                    {
                                        if (ts < firstDt) { firstDt = ts; }
                                        if (ts > lastDt) { lastDt = ts; }
                                    }
                                }
                            }
                        }
                    }
                }
            };

            using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                byte[] buf = new byte[1 << 20];
                MemoryStream line = new MemoryStream();
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    int start = 0;
                    for (int i = 0; i < n; i++)
                    {
                        if (buf[i] != 10) { continue; }
                        line.Write(buf, start, i - start);
                        processLine(line);
                        line.SetLength(0);
                        start = i + 1;
                    }
                    line.Write(buf, start, n - start);
                }
                processLine(line);
            }
            foreach (KeyValuePair<string, long[]> kv in usageMap)
            {
                long[] u = kv.Value;
                if (u[0] <= 0 && u[1] <= 0 && u[2] <= 0 && u[3] <= 0) { continue; }
                res.Calls++;
                res.In += u[0];
                res.Cc += u[1];
                res.Cr += u[2];
                res.Out += u[3];
                res.Cc1h += u[4];
                string m;
                if (!modelMap.TryGetValue(kv.Key, out m)) { m = "claude"; }
                AddModelTokens(res.ModelTokens, m, u[0], u[2], u[3], 1, u[1], u[4]);
            }
            if (firstDt != DateTime.MaxValue) { res.FirstTs = Iso(firstDt); }
            if (lastDt != DateTime.MinValue) { res.LastTs = Iso(lastDt); }
            return res;
        }

        public static void MergeSubagent(Question q, SubagentScanResult sub)
        {
            if (q == null || sub == null) { return; }
            if (sub.TaskIds != null && sub.TaskIds.Count > 0)
            {
                foreach (string tid in sub.TaskIds)
                {
                    if (!string.IsNullOrEmpty(tid) && !q.TaskIds.Contains(tid)) { q.TaskIds.Add(tid); }
                }
                q.HasTool = true;
            }
            if (sub.Calls <= 0) { return; }
            q.Calls += sub.Calls;
            q.In += sub.In;
            q.Cc += sub.Cc;
            q.Cc1h += sub.Cc1h;
            q.Cr += sub.Cr;
            q.Out += sub.Out;
            q.HasTool = true;
            foreach (KeyValuePair<string, long[]> kv in sub.ModelTokens)
            {
                long ccVal = kv.Value.Length > 4 ? kv.Value[4] : 0;
                long cc1hVal = kv.Value.Length > 5 ? kv.Value[5] : 0;
                AddModelTokens(q.ModelTokens, kv.Key, kv.Value[0], kv.Value[1], kv.Value[2], kv.Value[3], ccVal, cc1hVal);
            }
            if (!string.IsNullOrEmpty(sub.LastTs))
            {
                if (string.IsNullOrEmpty(q.EndTs))
                {
                    q.EndTs = sub.LastTs;
                }
                else if (StringComparer.Ordinal.Compare(sub.LastTs, q.EndTs) > 0)
                {
                    DateTime qEndDt, subEndDt;
                    if (DateTime.TryParse(q.EndTs, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out qEndDt) &&
                        DateTime.TryParse(sub.LastTs, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out subEndDt))
                    {
                        double extra = (subEndDt - qEndDt).TotalSeconds;
                        if (extra > 0)
                        {
                            double clamped = extra > MaxGapSec ? MaxGapSec : extra;
                            q.DurSec += (int)Math.Round(clamped);
                        }
                    }
                    q.EndTs = sub.LastTs;
                }
            }
            q.ModelTokensJson = SerializeModelTokens(q.ModelTokens);
        }
    }
}
'@

# 수집용 C# 을 컴파일해 불러온다(agy-db.ps1 의 Initialize-AgySqlite 와 같은 방식: 소스 해시가 든 이름으로 캐시 폴더에 두고 다음부터는 그대로 불러온다).
function Initialize-AgyUsageScanner {
    if ('AgyUsage.Scanner' -as [type]) { return }
    $src = $script:AgyUsageSource
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $hash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($src))).Replace('-', '')).Substring(0, 12).ToLowerInvariant()
    $sha.Dispose()
    $cacheDir = if ($env:AGY_DB_CACHE_DIR) { $env:AGY_DB_CACHE_DIR } else { Join-Path $env:USERPROFILE ".samjil\cache" }
    $dll = Join-Path $cacheDir ("agy-usage-{0}.dll" -f $hash)
    if (-not (Test-Path -LiteralPath $dll)) {
        try {
            New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
            $tmp = Join-Path $cacheDir ("agy-usage-{0}-{1}.tmp.dll" -f $hash, [Guid]::NewGuid().ToString("N"))
            Add-Type -TypeDefinition $src -Language CSharp -ReferencedAssemblies "System.Web.Extensions" -OutputAssembly $tmp -OutputType Library
            Copy-Item -LiteralPath $tmp -Destination $dll -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        } catch { }
    }
    if ('AgyUsage.Scanner' -as [type]) { return }
    if (Test-Path -LiteralPath $dll) {
        try { Add-Type -Path $dll; return } catch {}
    }
    Add-Type -TypeDefinition $src -Language CSharp -ReferencedAssemblies "System.Web.Extensions"
}

function Get-AgyUsageLockPath([string]$DbPath) { return (Join-Path (Split-Path $DbPath -Parent) "usage-collect.lock") }

# 지금 다른 프로세스가 수집 중인가(수집기는 잠금 파일을 혼자 열어 쥐고 있다).
function Test-AgyUsageCollecting([string]$DbPath) {
    $lockPath = Get-AgyUsageLockPath $DbPath
    if (-not (Test-Path -LiteralPath $lockPath)) { return $false }
    try {
        $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $fs.Dispose()
        return $false
    } catch { return $true }
}

function ConvertTo-AgyUsageIso([DateTime]$UtcTime) { return ($UtcTime.ToString("yyyy-MM-ddTHH:mm:ss.fff", [System.Globalization.CultureInfo]::InvariantCulture) + "Z") }

# 위임 작업 ID 들의 agy 쪽 값(모델 · 토큰 · 처리 시간 · 상태별 건수)을 tasks 에서 모은다. 아직 안 끝난 작업이 있으면 $null(다음 수집 때 다시 본다).
function Get-AgyUsageTaskSummary($Db, [string[]]$TaskIds) {
    $models = New-Object System.Collections.ArrayList
    $tokens = [long]0; $sec = [long]0; $ok = 0; $fail = 0; $cancel = 0
    foreach ($id in $TaskIds) {
        $rows = $Db.Query("SELECT model, total_tokens, elapsed_sec, status FROM tasks WHERE task_id = ? AND answer IS NOT NULL", [object[]]@($id))
        if ($rows.Count -eq 0) { return $null }
        $r = $rows[0]
        $m = [string]$r['model']
        if ($m -and -not $models.Contains($m)) { [void]$models.Add($m) }
        $n = [long]0
        if ([long]::TryParse([string]$r['total_tokens'], [ref]$n)) { $tokens += $n }
        $d = [double]0
        if ([double]::TryParse([string]$r['elapsed_sec'], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $sec += [long][math]::Round($d) }
        $st = ([string]$r['status']).ToUpperInvariant()
        if ($st -eq 'OK') { $ok++ } elseif ($st -eq 'CANCELLED') { $cancel++ } else { $fail++ }
    }
    return @{ Models = ($models -join ', '); Tokens = $tokens; Sec = $sec; Ok = $ok; Fail = $fail; Cancel = $cancel }
}

# agy -> agy 위임 작업의 질문 미리보기(@ 제거 · MakePreview) · 프로젝트(@cwd) · 시각 · 소요 시간을 모은다.
function Get-AgyUsageTaskMetaInfo([string]$TaskId, [string]$DataDir, [string]$RuntimeDir, $Db) {
    $project = ""
    $qBody = ""
    $tsStr = ""
    $durSec = 0L
    $tRows = @($Db.Query("SELECT timestamp, elapsed_sec, question FROM tasks WHERE task_id = ? LIMIT 1", [object[]]@($TaskId)))
    if ($tRows.Count -gt 0) {
        $tr = $tRows[0]
        if ($tr['question']) { $qBody = [string]$tr['question'] }
        if ($tr['timestamp']) { $tsStr = [string]$tr['timestamp'] }
        $d = [double]0
        if ($tr['elapsed_sec'] -and [double]::TryParse([string]$tr['elapsed_sec'], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            $durSec = [long][math]::Round([math]::Max(0.0, $d))
        }
    }
    $candFiles = @()
    if ($DataDir) {
        $candFiles += (Join-Path $DataDir "tasks\processed\$TaskId.md")
        $candFiles += (Join-Path $DataDir "tasks\processed\$TaskId.txt")
    }
    if ($RuntimeDir) {
        $candFiles += (Join-Path $RuntimeDir "inbox\$TaskId.md")
        $candFiles += (Join-Path $RuntimeDir "inbox\$TaskId.txt")
    }
    foreach ($cf in $candFiles) {
        if (-not (Test-Path -LiteralPath $cf -PathType Leaf)) { continue }
        try {
            $raw = [System.IO.File]::ReadAllText($cf, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            $lines = @($raw -split "\r?\n")
            $bodyLines = New-Object System.Collections.ArrayList
            $inHdr = $true
            foreach ($ln in $lines) {
                if ($inHdr -and $ln -match '^\s*@([A-Za-z]+)\s*:(.*)$') {
                    if ($Matches[1] -ieq 'cwd' -and -not $project) { $project = $Matches[2].Trim() }
                    continue
                }
                $inHdr = $false
                [void]$bodyLines.Add($ln)
            }
            if (-not $qBody) { $qBody = ($bodyLines -join "`n").Trim() }
            if ($project -and $qBody) { break }
        } catch {}
    }
    $qTs = ""
    if ($TaskId -match '^(?:claude|agy)_(\d{9,11})_\d+') {
        $qTs = ConvertTo-AgyUsageIso ([DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime)
    }
    $endTs = ""
    if ($tsStr) {
        $dtEnd = [datetime]::MinValue
        if ([datetime]::TryParse($tsStr, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$dtEnd)) {
            $endUtc = $dtEnd.ToUniversalTime()
            $endTs = ConvertTo-AgyUsageIso $endUtc
            if (-not $qTs) { $qTs = ConvertTo-AgyUsageIso $endUtc.AddSeconds(-$durSec) }
        }
    }
    if (-not $endTs -and $qTs) { $endTs = $qTs }
    if ($qBody) {
        $qBody = ([regex]::Replace($qBody, '^(?:\ufeff?\s*@[A-Za-z]+\s*:[^\r\n]*(?:\r?\n|$))+', '')).Trim()
    }
    return @{
        Project = $project
        Preview = $(if ($qBody) { [AgyUsage.Scanner]::MakePreview($qBody, $false) } else { "" })
        QTs     = $qTs
        EndTs   = $endTs
        DurSec  = $durSec
    }
}

# 한 번 수집한다. 다른 수집이 돌고 있으면 아무것도 하지 않는다. 돌려주는 값: @{ Ran; Files; Questions }
function Invoke-AgyUsageCollect([string]$DbPath, [string]$ProjectsDir, [string]$RuntimeDir = "", [int]$RetentionDays = 90, [string]$AgyBrainDir = "") {
    $out = @{ Ran = $false; Files = 0; Questions = 0 }
    $effBrainDir = if ($AgyBrainDir) { $AgyBrainDir } elseif ($env:AGY_USAGE_BRAIN_DIR) { $env:AGY_USAGE_BRAIN_DIR } else { "" }
    $lockPath = Get-AgyUsageLockPath $DbPath
    $lockDir = Split-Path $lockPath -Parent
    if (-not (Test-Path -LiteralPath $lockDir)) { New-Item -ItemType Directory -Force -Path $lockDir | Out-Null }
    $lock = $null
    try { $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) } catch { return $out }
    $db = $null
    try {
        Initialize-AgyUsageScanner
        $db = Open-AgyDb $DbPath
        $out.Ran = $true
        $cutUtc = [DateTime]::UtcNow.AddDays(-$RetentionDays)
        $cutIso = ConvertTo-AgyUsageIso $cutUtc

        # 1) 대화 기록: 바뀐 파일만, 지난번 위치부터
        $known = @{}
        foreach ($r in $db.Query("SELECT path, offset, mtime FROM usage_files", $null)) { $known[[string]$r['path']] = @{ Offset = [long]$r['offset']; Stamp = [string]$r['mtime'] } }
        $files = @()
        if ($ProjectsDir -and (Test-Path -LiteralPath $ProjectsDir -PathType Container)) {
            $files = @(Get-ChildItem -LiteralPath $ProjectsDir -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter "*.jsonl" -File -ErrorAction SilentlyContinue } |
                Where-Object { $_.LastWriteTimeUtc -ge $cutUtc } | Sort-Object LastWriteTimeUtc -Descending)
        }
        $seen = @{}
        foreach ($f in $files) {
            $seen[$f.FullName] = $true
            $session = $f.BaseName
            $filePath = $f.FullName

            $subFiles = New-Object System.Collections.Generic.List[object]
            $stampParts = New-Object System.Collections.Generic.List[string]
            [void]$stampParts.Add(("{0}/{1}" -f $f.LastWriteTimeUtc.Ticks, $f.Length))
            $subDir = Join-Path (Join-Path $f.DirectoryName $session) "subagents"
            if (Test-Path -LiteralPath $subDir -PathType Container) {
                foreach ($sf in @(Get-ChildItem -LiteralPath $subDir -Filter "*.jsonl" -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
                    [void]$subFiles.Add($sf)
                    $sName = $sf.BaseName
                    $sTag = if ($sName.Length -gt 12) { $sName.Substring(0, 12) } else { $sName }
                    [void]$stampParts.Add(("{0}:{1}/{2}" -f $sTag, $sf.LastWriteTimeUtc.Ticks, $sf.Length))
                }
            }

            $stamp = ($stampParts.ToArray() -join "|")
            $k = $known[$filePath]
            if ($k -and $k.Stamp -eq $stamp) { continue }
            $hasSubagents = ($subFiles.Count -gt 0)
            $offset = if (-not $hasSubagents -and $k -and $k.Offset -le $f.Length) { [long]$k.Offset } else { [long]0 }
            $res = $null
            try { $res = [AgyUsage.Scanner]::ScanFile($filePath, $offset) } catch { continue }

            if ($hasSubagents -and $res.Questions.Count -gt 0) {
                foreach ($sf in $subFiles) {
                    $subRes = $null
                    try { $subRes = [AgyUsage.Scanner]::ScanClaudeSubagentFile($sf.FullName) } catch { $subRes = $null }
                    if ($null -eq $subRes -or ($subRes.Calls -le 0 -and $subRes.TaskIds.Count -le 0)) { continue }
                    $targetQ = $null
                    if ($subRes.FirstTs) {
                        foreach ($candQ in $res.Questions) {
                            if ([string]::CompareOrdinal($candQ.QTs, $subRes.FirstTs) -le 0) {
                                $targetQ = $candQ
                            } else {
                                break
                            }
                        }
                    }
                    if ($null -eq $targetQ) { $targetQ = $res.Questions[0] }
                    [AgyUsage.Scanner]::MergeSubagent($targetQ, $subRes)
                }
            }

            $kept = @($res.Questions | Where-Object { $_.QTs -ge $cutIso })
            Invoke-AgyDbTransaction $db {
                if ($offset -eq 0) { [void]$db.Execute("DELETE FROM usage_questions WHERE session = ?", [object[]]@($session)) }
                elseif ($res.Questions.Count -gt 0) { [void]$db.Execute("DELETE FROM usage_questions WHERE session = ? AND q_ts >= ?", [object[]]@($session, [string]$res.Questions[0].QTs)) }
                foreach ($q in $kept) {
                    $mode = if ($q.TaskIds.Count -gt 0) { 'delegate' } elseif ($q.HasTool) { 'direct' } else { 'chat' }
                    [void]$db.Execute("INSERT OR REPLACE INTO usage_questions (session, q_ts, project, mode, claude_model, claude_effort, dur_sec, calls, in_tokens, cc_tokens, cc1h_tokens, cr_tokens, out_tokens, task_ids, preview, auto, end_ts, ctx_tokens, ctx_model, model_tokens) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                        [object[]]@($session, [string]$q.QTs, [string]$q.Project, $mode, [string]$q.Model, [string]$q.Effort, [long]$q.DurSec, [long]$q.Calls, [long]$q.In, [long]$q.Cc, [long]$q.Cc1h, [long]$q.Cr, [long]$q.Out,
                            (@($q.TaskIds) -join ','), [string]$q.Preview, $(if ($q.Auto) { [long]1 } else { [long]0 }), [string]$q.EndTs,
                            $(if ($q.CtxTokens -gt 0) { [long]$q.CtxTokens } else { $null }), $(if ($q.CtxModel) { [string]$q.CtxModel } else { $null }),
                            $(if ($q.ModelTokensJson) { [string]$q.ModelTokensJson } else { $null })))
                }
                [void]$db.Execute("INSERT OR REPLACE INTO usage_files (path, offset, mtime) VALUES (?,?,?)", [object[]]@($filePath, [long]$res.NextOffset, $stamp))
            } | Out-Null
            $out.Files++
            $out.Questions += $kept.Count
        }

        # 1.5) Antigravity 대화 기록(~/.gemini/antigravity/brain 및 기본 경로일 때 ~/.gemini/antigravity-cli/brain 포함)
        # 서브에이전트(parent_conversation_id / nesting_depth > 0)는 버리지 않고 최상위 부모 대화의 해당 턴에 합산한다.
        $brainDirsToScan = New-Object System.Collections.Generic.List[string]
        if ($effBrainDir -and (Test-Path -LiteralPath $effBrainDir -PathType Container)) {
            [void]$brainDirsToScan.Add($effBrainDir)
            $defaultDeskBrain = Join-Path $env:USERPROFILE ".gemini\antigravity\brain"
            $defaultCliBrain  = Join-Path $env:USERPROFILE ".gemini\antigravity-cli\brain"
            try {
                if ([string]::Equals([System.IO.Path]::GetFullPath($effBrainDir).TrimEnd('\'), [System.IO.Path]::GetFullPath($defaultDeskBrain).TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                    if (Test-Path -LiteralPath $defaultCliBrain -PathType Container) {
                        [void]$brainDirsToScan.Add($defaultCliBrain)
                    }
                }
            } catch {}
        }
        if ($brainDirsToScan.Count -gt 0) {
            $workerConvIds = @{}
            foreach ($r in $db.Query("SELECT session_id FROM tasks WHERE session_id IS NOT NULL AND session_id <> ''", $null)) {
                $workerConvIds[[string]$r['session_id']] = $true
            }
            $hasAgySessions = $false
            try {
                foreach ($r in $db.Query("SELECT conversation_id FROM agy_sessions WHERE conversation_id IS NOT NULL AND conversation_id <> ''", $null)) {
                    $workerConvIds[[string]$r['conversation_id']] = $true
                }
                $hasAgySessions = $true
            } catch {}
            if ($RuntimeDir) {
                $runDir = Join-Path $RuntimeDir "running"
                if (Test-Path -LiteralPath $runDir -PathType Container) {
                    foreach ($rf in @(Get-ChildItem -LiteralPath $runDir -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
                        $fsR = $null; $srR = $null
                        try {
                            $fsR = New-Object System.IO.FileStream($rf.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                            $srR = New-Object System.IO.StreamReader($fsR, [System.Text.Encoding]::UTF8, $true)
                            $rawR = $srR.ReadToEnd()
                            if ($rawR) { $rawR = $rawR.TrimStart([char]0xFEFF) }
                            if ($rawR -and $rawR.Trim()) {
                                $ro = ConvertFrom-Json -InputObject $rawR -ErrorAction Stop
                                if ($ro -and $ro.PSObject.Properties['conversation_id'] -and $ro.conversation_id) {
                                    $rcid = ([string]$ro.conversation_id).Trim()
                                    if ($rcid) {
                                        $workerConvIds[$rcid] = $true
                                        if (($rcid -notlike 'claude_*' -and $rcid -notlike 'agy_*')) {
                                            [void]$db.Execute("DELETE FROM usage_questions WHERE session = ?", [object[]]@("agy:" + $rcid))
                                        }
                                    }
                                }
                            }
                        } catch {} finally {
                            if ($srR) { try { $srR.Dispose() } catch {} }
                            if ($fsR) { try { $fsR.Dispose() } catch {} }
                        }
                    }
                }
            }

            # 이미 usage_questions 에 잔존하는 워처 위임 세션 중복 행 및 과거 미추적 워처 위임 행 정리
            $cleanupSql = if ($hasAgySessions) {
                @"
DELETE FROM usage_questions
WHERE session LIKE 'agy:%'
  AND session NOT LIKE 'agy:claude_%'  AND session NOT LIKE 'agy:agy\_%' ESCAPE '\'
  AND substr(session, 5) IN (
    SELECT session_id FROM tasks WHERE session_id IS NOT NULL AND session_id <> ''
    UNION
    SELECT conversation_id FROM agy_sessions WHERE conversation_id IS NOT NULL AND conversation_id <> ''
  )
"@
            } else {
                @"
DELETE FROM usage_questions
WHERE session LIKE 'agy:%'
  AND session NOT LIKE 'agy:claude_%'  AND session NOT LIKE 'agy:agy\_%' ESCAPE '\'
  AND substr(session, 5) IN (
    SELECT session_id FROM tasks WHERE session_id IS NOT NULL AND session_id <> ''
  )
"@
            }
            [void]$db.Execute($cleanupSql, $null)
            [void]$db.Execute(@"
DELETE FROM usage_questions
WHERE session LIKE 'agy:%'
  AND session NOT LIKE 'agy:claude_%'  AND session NOT LIKE 'agy:agy\_%' ESCAPE '\'
  AND mode <> 'delegate'
  AND (
    preview LIKE '[1. Goal]%'
    OR preview LIKE '%delegate-agy\runtime\prompts\%'
    OR preview LIKE '%delegate-agy/runtime/prompts/%'
  )
"@, $null)

            foreach ($bDir in $brainDirsToScan) {
                $isCliBrain = ($bDir.TrimEnd('\', '/') -match '(?i)[\\/]antigravity-cli[\\/]brain$')
                $agProjectMap = @{}
                $parentMap = @{}
                $childOnlySet = @{}
                $sumDb = Join-Path (Split-Path $bDir -Parent) "conversation_summaries.db"
                if (Test-Path -LiteralPath $sumDb -PathType Leaf) {
                    $sdb = $null
                    try {
                        $openRo = [AgySqlite.Db].GetMethod("OpenReadOnly", [type[]]@([string], [int]))
                        $sdb = if ($null -ne $openRo) { [AgySqlite.Db]::OpenReadOnly($sumDb, 2000) } else { [AgySqlite.Db]::Open($sumDb, 2000) }
                        foreach ($sr in $sdb.Query("SELECT conversation_id, workspace_uris, nesting_depth, parent_conversation_id FROM conversation_summaries", $null)) {
                            $cid = [string]$sr['conversation_id']
                            if (-not $cid) { continue }
                            $nd = [long]0
                            if ($null -ne $sr['nesting_depth'] -and -not ($sr['nesting_depth'] -is [System.DBNull])) { [void][long]::TryParse([string]$sr['nesting_depth'], [ref]$nd) }
                            $pcid = if ($null -ne $sr['parent_conversation_id'] -and -not ($sr['parent_conversation_id'] -is [System.DBNull])) { ([string]$sr['parent_conversation_id']).Trim() } else { "" }
                            if ($pcid) {
                                $parentMap[$cid] = $pcid
                                $childOnlySet[$cid] = $true
                            } elseif ($nd -gt 0) {
                                $childOnlySet[$cid] = $true
                            } elseif ($sr['workspace_uris']) {
                                try {
                                    $uris = @((ConvertFrom-Json -InputObject ([string]$sr['workspace_uris'])) | ForEach-Object { $_ })
                                    if ($uris.Count -gt 0 -and $uris[0]) {
                                        $u = [System.Uri]::UnescapeDataString([string]$uris[0])
                                        $u = ($u -replace '^file:///', '') -replace '/', '\'
                                        if ($u) { $agProjectMap[$cid] = $u }
                                    }
                                } catch {}
                            }
                        }
                    } catch {} finally { if ($null -ne $sdb) { $sdb.Dispose() } }
                }

                $subagentsByRoot = @{}
                foreach ($cid in $parentMap.Keys) {
                    $rootId = $cid
                    for ($hop = 0; $hop -lt 16; $hop++) {
                        if ($parentMap.ContainsKey($rootId)) {
                            $nxt = $parentMap[$rootId]
                            if (-not $nxt -or $nxt -eq $rootId) { break }
                            $rootId = $nxt
                        } else {
                            break
                        }
                    }
                    if ($workerConvIds.ContainsKey($rootId)) {
                        $workerConvIds[$cid] = $true
                        continue
                    }
                    if ($rootId -and $rootId -ne $cid) {
                        if (-not $subagentsByRoot.ContainsKey($rootId)) {
                            $subagentsByRoot[$rootId] = New-Object System.Collections.Generic.List[string]
                        }
                        [void]$subagentsByRoot[$rootId].Add($cid)
                    }
                }

                foreach ($convDir in @(Get-ChildItem -LiteralPath $bDir -Directory -ErrorAction SilentlyContinue)) {
                    $convId = $convDir.Name
                    if ($workerConvIds.ContainsKey($convId) -or $childOnlySet.ContainsKey($convId)) { continue }
                    $tp = Join-Path $convDir.FullName ".system_generated\logs\transcript.jsonl"
                    if (-not (Test-Path -LiteralPath $tp -PathType Leaf)) { continue }
                    $fi = Get-Item -LiteralPath $tp -ErrorAction SilentlyContinue
                    if ($null -eq $fi) { continue }

                    $childTps = New-Object System.Collections.Generic.List[string]
                    $stampParts = New-Object System.Collections.Generic.List[string]
                    [void]$stampParts.Add(("{0}/{1}" -f $fi.LastWriteTimeUtc.Ticks, $fi.Length))
                    $latestWriteUtc = $fi.LastWriteTimeUtc

                    if ($subagentsByRoot.ContainsKey($convId)) {
                        foreach ($scid in @($subagentsByRoot[$convId] | Sort-Object)) {
                            $ctp = Join-Path (Join-Path $bDir $scid) ".system_generated\logs\transcript.jsonl"
                            if (-not (Test-Path -LiteralPath $ctp -PathType Leaf)) { continue }
                            $cfi = Get-Item -LiteralPath $ctp -ErrorAction SilentlyContinue
                            if ($null -eq $cfi) { continue }
                            [void]$childTps.Add($ctp)
                            [void]$stampParts.Add(("{0}:{1}/{2}" -f $scid.Substring(0, [math]::Min(8, $scid.Length)), $cfi.LastWriteTimeUtc.Ticks, $cfi.Length))
                            if ($cfi.LastWriteTimeUtc -gt $latestWriteUtc) { $latestWriteUtc = $cfi.LastWriteTimeUtc }
                        }
                    }

                    if ($latestWriteUtc -lt $cutUtc) { continue }
                    $seen[$tp] = $true
                    $stamp = ($stampParts.ToArray() -join "|")
                    $k = $known[$tp]
                    if ($k -and $k.Stamp -eq $stamp) { continue }
                    # 서브에이전트가 붙은 대화는 자식 시작 시각이 이전 턴일 수 있어 처음부터 다시 스캔해 정확한 부모 턴에 귀속한다.
                    $hasSubagents = ($childTps.Count -gt 0)
                    $offset = if (-not $hasSubagents -and $k -and $k.Offset -le $fi.Length) { [long]$k.Offset } else { [long]0 }
                    $defProj = if ($agProjectMap.ContainsKey($convId)) { [string]$agProjectMap[$convId] } else { "" }
                    $session = "agy:" + $convId
                    $initOrchPlanner = ""
                    if ($offset -gt 0) {
                        try {
                            $prevRows = @($db.Query("SELECT claude_model FROM usage_questions WHERE session = ? ORDER BY q_ts DESC LIMIT 1", [object[]]@($session)))
                            if ($prevRows.Count -gt 0) {
                                $prevMod = [string]$prevRows[0]['claude_model']
                                if ($prevMod -match '^(?i)orchestrator:(.+)$') {
                                    $initOrchPlanner = $Matches[1].Trim()
                                }
                            }
                        } catch {}
                    }
                    $res = $null
                    try { $res = [AgyUsage.Scanner]::ScanAgyFile($tp, $offset, $defProj, $initOrchPlanner) } catch { continue }

                    if ($hasSubagents -and $res.Questions.Count -gt 0) {
                        foreach ($ctp in $childTps) {
                            $subRes = $null
                            try { $subRes = [AgyUsage.Scanner]::ScanAgySubagentFile($ctp) } catch { $subRes = $null }
                            if ($null -eq $subRes -or ($subRes.Calls -le 0 -and $subRes.TaskIds.Count -le 0)) { continue }
                            $targetQ = $null
                            if ($subRes.FirstTs) {
                                foreach ($candQ in $res.Questions) {
                                    if ([string]::CompareOrdinal($candQ.QTs, $subRes.FirstTs) -le 0) {
                                        $targetQ = $candQ
                                    } else {
                                        break
                                    }
                                }
                            }
                            if ($null -eq $targetQ) { $targetQ = $res.Questions[0] }
                            [AgyUsage.Scanner]::MergeSubagent($targetQ, $subRes)
                        }
                    }

                    $firstPreview = if ($res.Questions.Count -gt 0) { [string]$res.Questions[0].Preview } else { "" }
                    $hasDelegateInRes = (@($res.Questions | Where-Object { $_.TaskIds.Count -gt 0 }).Count -gt 0)
                    if ($isCliBrain -and $res.Questions.Count -gt 0 -and -not $hasDelegateInRes -and (
                        $res.IsDelegationWatcher -or
                        $firstPreview -match '^\[1\.\s*Goal\]' -or
                        $firstPreview -match '(?i)delegate-agy[\\/]runtime[\\/]prompts[\\/]prompt_'
                    )) {
                        Invoke-AgyDbTransaction $db {
                            [void]$db.Execute("DELETE FROM usage_questions WHERE session = ?", [object[]]@($session))
                            [void]$db.Execute("INSERT OR REPLACE INTO usage_files (path, offset, mtime) VALUES (?,?,?)", [object[]]@($tp, [long]$res.NextOffset, $stamp))
                        } | Out-Null
                        continue
                    }
                    $kept = @($res.Questions | Where-Object { $_.QTs -ge $cutIso })
                    Invoke-AgyDbTransaction $db {
                        if ($offset -eq 0) { [void]$db.Execute("DELETE FROM usage_questions WHERE session = ?", [object[]]@($session)) }
                        elseif ($res.Questions.Count -gt 0) { [void]$db.Execute("DELETE FROM usage_questions WHERE session = ? AND q_ts >= ?", [object[]]@($session, [string]$res.Questions[0].QTs)) }
                        foreach ($q in $kept) {
                            $mode = if ($q.TaskIds.Count -gt 0) { 'delegate' } elseif ($q.HasTool) { 'direct' } else { 'chat' }
                            [void]$db.Execute("INSERT OR REPLACE INTO usage_questions (session, q_ts, project, mode, claude_model, claude_effort, dur_sec, calls, in_tokens, cc_tokens, cc1h_tokens, cr_tokens, out_tokens, task_ids, preview, auto, end_ts, ctx_tokens, ctx_model, model_tokens) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                                [object[]]@($session, [string]$q.QTs, [string]$q.Project, $mode, [string]$q.Model, '', [long]$q.DurSec, [long]$q.Calls, [long]$q.In, [long]0, [long]0, [long]$q.Cr, [long]$q.Out,
                                    (@($q.TaskIds) -join ','), [string]$q.Preview, $(if ($q.Auto) { [long]1 } else { [long]0 }), [string]$q.EndTs,
                                    $(if ($q.CtxTokens -gt 0) { [long]$q.CtxTokens } else { $null }), $(if ($q.CtxModel) { [string]$q.CtxModel } else { $null }),
                                    $(if ($q.ModelTokensJson) { [string]$q.ModelTokensJson } else { $null })))
                        }
                        [void]$db.Execute("INSERT OR REPLACE INTO usage_files (path, offset, mtime) VALUES (?,?,?)", [object[]]@($tp, [long]$res.NextOffset, $stamp))
                    } | Out-Null
                    $out.Files++
                    $out.Questions += $kept.Count
                }
            }
        }

        # 2) claude-meta · 3) 사유 기록 · 4) agy 쪽 값 채우기를 단일 트랜잭션으로 묶어 중간 상태 노출 방지
        Invoke-AgyDbTransaction $db {
            $metaDir = if ($RuntimeDir) { Join-Path $RuntimeDir "claude-meta" } else { "" }
            $dbDataDir = Split-Path $DbPath -Parent
            if ($metaDir -and (Test-Path -LiteralPath $metaDir -PathType Container)) {
                $owner = @{}
                $agyExisting = @{}
                foreach ($r in $db.Query("SELECT session, q_ts, task_ids, dur_sec, agy_tokens, preview FROM usage_questions WHERE task_ids IS NOT NULL AND task_ids <> ''", $null)) {
                    $rSess = [string]$r['session']
                    $rQTs = [string]$r['q_ts']
                    if ($rSess.StartsWith('agy:')) {
                        $agyExisting[$rSess] = @{ QTs = $rQTs; DurSec = [long]$r['dur_sec']; AgyTokens = $r['agy_tokens']; Preview = [string]$r['preview'] }
                    }
                    foreach ($tid in ([string]$r['task_ids'] -split ',')) { if ($tid) { $owner[$tid] = @{ Session = $rSess; QTs = $rQTs } } }
                }
                foreach ($mf in @(Get-ChildItem -LiteralPath $metaDir -Filter "*.json" -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -like 'claude_*' -or $_.BaseName -like 'agy_*' })) {
                    $tid = $mf.BaseName
                    $meta = $null
                    try { $meta = [System.IO.File]::ReadAllText($mf.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { continue }
                    if (-not $meta) { continue }
                    $own = $owner[$tid]
                    $sess = ([string]$meta.session) -replace '[^A-Za-z0-9_-]', ''
                    if (-not $own -and $sess -and $tid -match '^(?:claude|agy)_(\d{9,11})_\d+$') {
                        $subIso = ConvertTo-AgyUsageIso ([DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime.AddSeconds(1))
                        $hit = $db.Query("SELECT q_ts, task_ids FROM usage_questions WHERE session = ? AND q_ts <= ? ORDER BY q_ts DESC LIMIT 1", [object[]]@($sess, $subIso))
                        if ($hit.Count -gt 0) {
                            $ids = @(([string]$hit[0]['task_ids'] -split ',') | Where-Object { $_ }) + $tid
                            [void]$db.Execute("UPDATE usage_questions SET mode = 'delegate', task_ids = ?, agy_tokens = NULL WHERE session = ? AND q_ts = ?", [object[]]@(($ids -join ','), $sess, [string]$hit[0]['q_ts']))
                            $own = @{ Session = $sess; QTs = [string]$hit[0]['q_ts'] }
                            $owner[$tid] = $own
                        }
                    }
                    # 비-Claude 호출자(Antigravity -> agy): 실제 agy:<src_session> 행이 있으면 거기에 붙이고, 없으면 'agy:<tid>' 질문 행을 만든다
                    $metaSrcClient = if ($meta.PSObject.Properties['src_client'] -and $meta.src_client) { ([string]$meta.src_client).Trim() } else { "" }
                    $metaSrcModel = if ($meta.PSObject.Properties['src_model'] -and $meta.src_model) { ([string]$meta.src_model).Trim() } else { "" }
                    $metaSrcSess = if ($meta.PSObject.Properties['src_session'] -and $meta.src_session) { ([string]$meta.src_session) -replace '[^A-Za-z0-9_-]', '' } else { "" }
                    if (-not $own -and -not $sess -and $metaSrcSess -and $tid -match '^(?:claude|agy)_(\d{9,11})_\d+$') {
                        $subIso = ConvertTo-AgyUsageIso ([DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime.AddSeconds(1))
                        $agRealSess = "agy:" + $metaSrcSess
                        $hit = $db.Query("SELECT q_ts, task_ids, project FROM usage_questions WHERE session = ? AND q_ts <= ? ORDER BY q_ts DESC LIMIT 1", [object[]]@($agRealSess, $subIso))
                        if ($hit.Count -gt 0) {
                            $ids = @(([string]$hit[0]['task_ids'] -split ',') | Where-Object { $_ })
                            if ($ids -notcontains $tid) { $ids = @($ids) + $tid }
                            $hitProj = if ($null -ne $hit[0]['project'] -and -not ($hit[0]['project'] -is [System.DBNull])) { [string]$hit[0]['project'] } else { "" }
                            $fillProj = ""
                            if (-not $hitProj) {
                                $tMeta = Get-AgyUsageTaskMetaInfo $tid $dbDataDir $RuntimeDir $db
                                if ($tMeta.Project) { $fillProj = [string]$tMeta.Project }
                            }
                            [void]$db.Execute("UPDATE usage_questions SET mode = 'delegate', task_ids = ?, agy_tokens = NULL, project = CASE WHEN project IS NULL OR project = '' THEN ? ELSE project END WHERE session = ? AND q_ts = ?",
                                [object[]]@(($ids -join ','), $fillProj, $agRealSess, [string]$hit[0]['q_ts']))
                            $own = @{ Session = $agRealSess; QTs = [string]$hit[0]['q_ts'] }
                            $owner[$tid] = $own
                            [void]$db.Execute("DELETE FROM usage_questions WHERE session = ?", [object[]]@("agy:" + $tid))
                            $agyExisting.Remove("agy:" + $tid)
                        }
                    }
                    if ((-not $own -or $own.Session -eq ("agy:" + $tid)) -and -not $sess -and ($metaSrcClient -or $metaSrcModel)) {
                        $agySessKey = "agy:" + $tid
                        $agEx = $agyExisting[$agySessKey]
                        $needWrite = (-not $agEx) -or ($null -eq $agEx.AgyTokens) -or ($agEx.DurSec -le 0) -or ($agEx.Preview -like '@*')
                        if ($needWrite) {
                            $tMeta = Get-AgyUsageTaskMetaInfo $tid $dbDataDir $RuntimeDir $db
                            $agQTs = if ($tMeta.QTs) { $tMeta.QTs } else { ConvertTo-AgyUsageIso $mf.CreationTimeUtc }
                            if ($agQTs -ge $cutIso) {
                                $agEndTs = if ($tMeta.EndTs) { $tMeta.EndTs } else { $agQTs }
                                if (-not $agEx) {
                                    [void]$db.Execute("INSERT OR REPLACE INTO usage_questions (session, q_ts, project, mode, claude_model, claude_effort, dur_sec, calls, in_tokens, cc_tokens, cc1h_tokens, cr_tokens, out_tokens, task_ids, preview, auto, end_ts, ctx_tokens, ctx_model) VALUES (?,?,?,'delegate',?,'',?,0,0,0,0,0,0,?,?,0,?,NULL,NULL)",
                                        [object[]]@($agySessKey, $agQTs, [string]$tMeta.Project, $metaSrcModel, [long]$tMeta.DurSec, $tid, [string]$tMeta.Preview, $agEndTs))
                                    $own = @{ Session = $agySessKey; QTs = $agQTs }
                                    $owner[$tid] = $own
                                    $agyExisting[$agySessKey] = @{ QTs = $agQTs; DurSec = [long]$tMeta.DurSec; AgyTokens = $null }
                                } elseif ($tMeta.DurSec -gt 0 -or $tMeta.EndTs -ne $agEx.QTs -or $tMeta.Project -or $tMeta.Preview) {
                                    [void]$db.Execute("UPDATE usage_questions SET dur_sec = CASE WHEN ? > 0 THEN ? ELSE dur_sec END, end_ts = CASE WHEN ? <> '' THEN ? ELSE end_ts END, project = CASE WHEN project IS NULL OR project = '' THEN ? ELSE project END, preview = CASE WHEN ? <> '' AND (preview IS NULL OR preview = '' OR preview LIKE '@%') THEN ? ELSE preview END, claude_model = CASE WHEN claude_model IS NULL OR claude_model = '' THEN ? ELSE claude_model END WHERE session = ? AND q_ts = ?",
                                        [object[]]@([long]$tMeta.DurSec, [long]$tMeta.DurSec, $agEndTs, $agEndTs, [string]$tMeta.Project, [string]$tMeta.Preview, [string]$tMeta.Preview, $metaSrcModel, $agySessKey, $agEx.QTs))
                                    $own = @{ Session = $agySessKey; QTs = $agEx.QTs }
                                }
                            }
                        } elseif (-not $own) {
                            $own = @{ Session = $agySessKey; QTs = $agEx.QTs }
                        }
                    }
                    $reason = (([string]$meta.reason) -replace '\s+', ' ').Trim()
                    if ($own -and $reason) {
                        if ($reason.Length -gt 200) { $reason = $reason.Substring(0, 200) }
                        [void]$db.Execute("UPDATE usage_questions SET reason = ? WHERE session = ? AND q_ts = ? AND (reason IS NULL OR reason <> ?)", [object[]]@($reason, $own.Session, $own.QTs, $reason))
                    }
                    # 서브에이전트가 보낸 위임이면 서브에이전트 모델 · 노력 단계도 붙인다(한 질문에 여럿이면 먼저 기록된 값을 유지)
                    $agentModel = ([string]$meta.agent_model).Trim()
                    if ($own -and $agentModel) {
                        $agentEffort = ([string]$meta.agent_effort).Trim().ToLowerInvariant()
                        [void]$db.Execute("UPDATE usage_questions SET agent_model = ?, agent_effort = ? WHERE session = ? AND q_ts = ? AND (agent_model IS NULL OR agent_model = '')", [object[]]@($agentModel, $agentEffort, $own.Session, $own.QTs))
                    }
                }
            }

            # 3) 사유 기록(note-choice.ps1): 같은 세션에서 "질문 시작 <= 기록 시각 < 다음 질문 시작" 인 질문에 첫 기록을 붙인다
            [void]$db.Execute("UPDATE usage_questions SET reason = (SELECT n.reason FROM usage_notes n WHERE n.session = usage_questions.session AND n.noted_at >= usage_questions.q_ts AND n.noted_at < COALESCE((SELECT MIN(q2.q_ts) FROM usage_questions q2 WHERE q2.session = usage_questions.session AND q2.q_ts > usage_questions.q_ts), '9999') ORDER BY n.noted_at, n.id LIMIT 1) WHERE reason IS NULL AND session IN (SELECT DISTINCT session FROM usage_notes)", $null)

            # 4) 위임 행의 agy 쪽 값: 작업이 모두 끝난 행만 채운다
            foreach ($r in @($db.Query("SELECT session, q_ts, task_ids FROM usage_questions WHERE mode = 'delegate' AND agy_tokens IS NULL", $null))) {
                $sum = Get-AgyUsageTaskSummary $db @(([string]$r['task_ids'] -split ',') | Where-Object { $_ })
                if ($null -eq $sum) { continue }
                [void]$db.Execute("UPDATE usage_questions SET agy_models = ?, agy_tokens = ?, agy_sec = ?, task_ok = ?, task_fail = ?, task_cancel = ? WHERE session = ? AND q_ts = ?",
                    [object[]]@([string]$sum.Models, [long]$sum.Tokens, [long]$sum.Sec, [long]$sum.Ok, [long]$sum.Fail, [long]$sum.Cancel, [string]$r['session'], [string]$r['q_ts']))
            }
        } | Out-Null

        # 4.5) 끝난 위임 중 task_models 가 비어 있고 대화 기록이 아직 남아 있는 건을 한 번씩 채운다(멱등)
        try { [void](Invoke-AgyTaskModelsBackfillWithDb $db) } catch {}

        # 5) 보관: 90일 지난 행과, 더는 보지 않는 파일의 위치 기록을 지운다
        [void]$db.Execute("DELETE FROM usage_questions WHERE q_ts < ?", [object[]]@($cutIso))
        [void]$db.Execute("DELETE FROM usage_notes WHERE noted_at < ?", [object[]]@($cutIso))
        foreach ($p in @($known.Keys)) { if (-not $seen.ContainsKey($p)) { [void]$db.Execute("DELETE FROM usage_files WHERE path = ?", [object[]]@($p)) } }
        Set-AgyMeta $db 'usage_updated_at' (ConvertTo-AgyUsageIso ([DateTime]::UtcNow))
    } finally {
        if ($null -ne $db) { $db.Dispose() }
        if ($null -ne $lock) { $lock.Dispose() }
    }
    return $out
}

function Get-AgyUsageMedian($Values) {
    $list = @($Values | Where-Object { $null -ne $_ } | Sort-Object)
    if ($list.Count -eq 0) { return $null }
    $mid = [int][math]::Floor($list.Count / 2)
    if ($list.Count % 2 -eq 1) { return [long]$list[$mid] }
    return [long][math]::Round(([double]$list[$mid - 1] + [double]$list[$mid]) / 2)
}

function Get-AgyUsageSum($Values) {
    $s = [long]0
    foreach ($v in @($Values)) { if ($null -ne $v) { $s += [long]$v } }
    return $s
}

# "claude-opus-5-5-20260101" -> "opus-5-5" (화면에 보일 짧은 이름)
function ConvertTo-AgyUsageShortModel([string]$Model) {
    return (([string]$Model) -replace '^claude-', '' -replace '-\d{8}$', '')
}

# Claude 모델 + 노력 단계: "opus-5-5" + "high" -> "opus-5-5 (high)". 노력을 모르면(예전 기록) 모델만.
function ConvertTo-AgyUsageClaudeLabel([string]$ShortModel, [string]$Effort) {
    if (-not $ShortModel) { return "" }
    if ($Effort -and $Effort.Trim()) { return ("{0} ({1})" -f $ShortModel, $Effort.Trim().ToLowerInvariant()) }
    return $ShortModel
}

# agy 모델 목록("gemini-4-hydrogen-medium, gemini-4-carbon-high")을 짧은 이름으로: "4-hydrogen-medium, 4-carbon-high"(agy-models.ps1 의 Get-AgyModelShortName)
function ConvertTo-AgyUsageAgyShort([string]$Models) {
    if (-not $Models) { return "" }
    if (-not (Get-Command Get-AgyModelShortName -ErrorAction SilentlyContinue)) {
        $lib = Join-Path $script:AgyUsageScriptDir "agy-models.ps1"
        if ($script:AgyUsageScriptDir -and (Test-Path -LiteralPath $lib)) { . $lib }
    }
    $parts = @(([string]$Models -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (Get-Command Get-AgyModelShortName -ErrorAction SilentlyContinue) { $parts = @($parts | ForEach-Object { Get-AgyModelShortName $_ }) }
    return ($parts -join ', ')
}

# 이미 열린 DB 연결에서 task_models 가 없는 완료 작업을 대화 기록으로 채운다(세션당 한 번만 읽고 멱등).
function Invoke-AgyTaskModelsBackfillWithDb($Db, [string]$AgyHome = "") {
    $res = @{ Checked = 0; Backfilled = 0; Rows = 0 }
    if ($null -eq $Db) { return $res }
    if (-not (Get-Command New-AgyUsageState -ErrorAction SilentlyContinue)) {
        $progLib = Join-Path $script:AgyUsageScriptDir "agy-progress.ps1"
        if ($script:AgyUsageScriptDir -and (Test-Path -LiteralPath $progLib)) { try { . $progLib } catch {} }
    }
    if (-not (Get-Command New-AgyUsageState -ErrorAction SilentlyContinue) -or -not (Get-Command Save-TaskModels -ErrorAction SilentlyContinue)) {
        return $res
    }
    $homeDir = if ($AgyHome) {
        $AgyHome
    } elseif (Get-Command Get-AgyHomeDir -ErrorAction SilentlyContinue) {
        Get-AgyHomeDir
    } else {
        Join-Path $env:USERPROFILE ".gemini\antigravity-cli"
    }

    $sql = "SELECT t.task_id, t.session_id, t.timestamp, t.elapsed_sec, t.process FROM tasks t WHERE t.answer IS NOT NULL AND t.session_id IS NOT NULL AND t.session_id <> '' AND (t.context_tokens IS NULL OR NOT EXISTS (SELECT 1 FROM task_models tm WHERE tm.task_id = t.task_id))"
    $candidates = @($Db.Query($sql, $null))
    $res.Checked = $candidates.Count
    if ($candidates.Count -eq 0) { return $res }

    $bySess = @{}
    foreach ($c in $candidates) {
        $sid = [string]$c['session_id']
        if (-not $sid) { continue }
        if (-not $bySess.ContainsKey($sid)) { $bySess[$sid] = New-Object System.Collections.ArrayList }
        [void]$bySess[$sid].Add($c)
    }

    foreach ($sid in $bySess.Keys) {
        try {
            $tp = if (Get-Command Get-AgyTranscriptUsageFile -ErrorAction SilentlyContinue) {
                Get-AgyTranscriptUsageFile $homeDir $sid
            } else {
                $cand = Get-AgyTranscriptPath $homeDir $sid
                if ($cand -and (Test-Path -LiteralPath $cand -PathType Leaf)) { $cand } else { $null }
            }
            if (-not $tp) { continue }
            $state = New-AgyUsageState $tp
            Update-AgyUsageState $state
            foreach ($t in $bySess[$sid]) {
                try {
                    $tid = [string]$t['task_id']
                    if (-not $tid) { continue }
                    $range = if (Get-Command Resolve-AgyTaskStepRange -ErrorAction SilentlyContinue) {
                        Resolve-AgyTaskStepRange $state $t['process'] $t
                    } else {
                        @{ MinStep = 0; MaxStep = 0 }
                    }
                    $sum = Get-AgyUsageSummary $state $range.MaxStep $null $range.MinStep
                    if ($null -ne $sum) {
                        # 컨텍스트 크기(tasks.context_tokens)는 비어 있을 때만 채운다
                        if (Get-Command Save-TaskContext -ErrorAction SilentlyContinue) { try { [void](Save-TaskContext $Db $tid $sum.Context) } catch {} }
                        if (@($sum.ByModel).Count -gt 0 -and (Save-TaskModels $Db $tid $sum.ByModel)) {
                            $res.Backfilled++
                            $res.Rows += @($sum.ByModel).Count
                        }
                    }
                } catch {}
            }
        } catch {}
    }
    return $res
}

# DB 경로를 받아 task_models 를 백필한다(대화 기록이 남아 있는 완료 작업만, 멱등).
function Invoke-AgyTaskModelsBackfill([string]$DbPath, [string]$AgyHome = "") {
    $res = @{ Checked = 0; Backfilled = 0; Rows = 0 }
    if (-not $DbPath -or -not (Test-Path -LiteralPath $DbPath -PathType Leaf)) { return $res }
    $db = Open-AgyDb $DbPath
    try {
        return (Invoke-AgyTaskModelsBackfillWithDb $db $AgyHome)
    } finally {
        $db.Dispose()
    }
}

# /api/v2/stats 의 본문(JSON 글자). 기간은 UTC 기록 시각끼리 비교하고, 일별 묶음만 이 PC 의 현지 날짜로 한다.
# 모델 컨텍스트 창 크기: models.json 의 context_window({claude: {키: 토큰|null}, agy: {...}}) 를 models.local.json 이 키 단위로 덮어쓴다.
# 반환: @{ claude = @{키 = 토큰}; agy = @{키 = 토큰} } (null · 잘못된 값은 "모름" 이라 넣지 않는다)
function Get-AgyContextWindowConfig {
    $cfgDir = ""
    if ($env:AGY_MODELS_CONFIG_DIR) { $cfgDir = [string]$env:AGY_MODELS_CONFIG_DIR }
    else {
        $c1 = Join-Path (Split-Path (Split-Path $script:AgyUsageScriptDir -Parent) -Parent) "config"
        $c2 = Join-Path $env:USERPROFILE ".samjil\delegate-agy\config"
        if (Test-Path -LiteralPath (Join-Path $c1 "models.json") -PathType Leaf) { $cfgDir = $c1 }
        elseif (Test-Path -LiteralPath (Join-Path $c2 "models.json") -PathType Leaf) { $cfgDir = $c2 }
        else { $cfgDir = $c1 }
    }
    $res = @{ claude = @{}; agy = @{} }
    foreach ($name in @("models.json", "models.local.json")) {
        $p = Join-Path $cfgDir $name
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        try {
            $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            if (-not $raw.Trim()) { continue }
            $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
            if ($null -eq $obj -or -not $obj.PSObject.Properties["context_window"] -or $null -eq $obj.context_window) { continue }
            foreach ($side in @("claude", "agy")) {
                $sp = $obj.context_window.PSObject.Properties[$side]
                if ($null -eq $sp -or $null -eq $sp.Value) { continue }
                foreach ($prop in $sp.Value.PSObject.Properties) {
                    $key = ([string]$prop.Name).Trim().ToLowerInvariant()
                    if (-not $key) { continue }
                    $v = $prop.Value
                    $n = [double]0
                    if ($null -eq $v -or $v -is [bool] -or -not [double]::TryParse(([string]$v).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n) -or $n -le 0) {
                        if ($res[$side].ContainsKey($key)) { [void]$res[$side].Remove($key) }
                        continue
                    }
                    $res[$side][$key] = [int64]$n
                }
            }
        } catch {}
    }
    return $res
}

# 모델 이름에 들어 있는 키 가운데 가장 긴 것의 창 크기. 없거나 모르면 default, 그것도 없으면 $null.
function Resolve-AgyContextWindow($Map, [string]$ModelId) {
    if ($null -eq $Map) { return $null }
    $id = ([string]$ModelId).ToLowerInvariant()
    $best = ""
    if ($id) { foreach ($k in $Map.Keys) { if ($k -ne "default" -and $id.Contains($k) -and $k.Length -gt $best.Length) { $best = $k } } }
    if ($best) { return [int64]$Map[$best] }
    if ($Map.ContainsKey("default")) { return [int64]$Map["default"] }
    return $null
}

function Get-AgyUsageStatsJson([string]$DbPath, [int]$Days = 7, [bool]$Collecting = $false, [int]$RowLimit = 200, [string]$RuntimeDir = "", [string]$ProjectsDir = "", [datetime]$NowUtc = [datetime]::MinValue, [string]$Client = "") {
    if (@(7, 30, 90) -notcontains $Days) { $Days = 7 }
    $normClient = if ($null -ne $Client) { $Client.Trim().ToLowerInvariant() } else { "" }
    if (@("", "claude", "agy", "claude_direct", "agy_direct", "agy_delegate") -notcontains $normClient) { $normClient = "" }
    $evalNow = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }

    if (-not (Get-Command Get-LimitsEstimateAtTime -ErrorAction SilentlyContinue)) {
        $leCands = @(
            (Join-Path $script:AgyUsageScriptDir "limits-estimate.ps1"),
            (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\limits-estimate.ps1")
        )
        foreach ($lc in $leCands) {
            if ($lc -and (Test-Path -LiteralPath $lc -PathType Leaf)) {
                try { . $lc; break } catch {}
            }
        }
    }

    $rows = @()
    $updated = $null
    $taskInfo = @{}
    $runningModels = @{}
    $taskModelsMap = @{}
    $claudeUsageMap = @{}
    $subQuotasMap = @{}
    if (Test-Path -LiteralPath $DbPath) {
        $db = Open-AgyDb $DbPath
        try {
            $updated = Get-AgyMeta $db 'usage_updated_at'
            $since = ConvertTo-AgyUsageIso ($evalNow.AddDays(-$Days))
            $rows = @($db.Query("SELECT * FROM usage_questions WHERE q_ts >= ? ORDER BY q_ts DESC", [object[]]@($since)))
            # 위임 질문의 작업별 모델 · 결과 · 걸린 시간(화면에서 작업을 펼칠 때 칩으로 보인다)
            $allIds = New-Object System.Collections.ArrayList
            foreach ($r in $rows) { foreach ($tid in ([string]$r['task_ids'] -split ',')) { if ($tid) { [void]$allIds.Add($tid) } } }
            for ($i = 0; $i -lt $allIds.Count; $i += 500) {
                $chunk = @($allIds[$i..([math]::Min($i + 499, $allIds.Count - 1))])
                $marks = (@($chunk | ForEach-Object { '?' }) -join ',')
                foreach ($t in $db.Query("SELECT task_id, model, status, elapsed_sec, tried_models, question, input_tokens, output_tokens, total_tokens, timestamp, context_tokens, context_size, account, fallback_from FROM tasks WHERE task_id IN ($marks)", [object[]]$chunk)) {
                    $taskInfo[[string]$t['task_id']] = $t
                }
            }
            # 아직 끝나지 않아 tasks 행이 없는 작업은 running\<ID>.json 의 model 을 읽는다
            $runDir = if ($RuntimeDir) { Join-Path $RuntimeDir "running" } else { "" }
            if ($runDir -and (Test-Path -LiteralPath $runDir -PathType Container)) {
                foreach ($tid in $allIds) {
                    if (-not $tid -or $runningModels.ContainsKey($tid)) { continue }
                    if ($taskInfo.ContainsKey($tid) -and $taskInfo[$tid]['model']) { continue }
                    if ($tid -notmatch '^[A-Za-z0-9_-]+$') { continue }
                    $claimPath = Join-Path $runDir ($tid + ".json")
                    if (-not (Test-Path -LiteralPath $claimPath -PathType Leaf)) { continue }
                    $fs = $null
                    $sr = $null
                    try {
                        $fs = New-Object System.IO.FileStream($claimPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
                        $rawClaim = $sr.ReadToEnd()
                        if ($rawClaim) { $rawClaim = $rawClaim.TrimStart([char]0xFEFF) }
                        if ($rawClaim -and $rawClaim.Trim()) {
                            $cObj = ConvertFrom-Json -InputObject $rawClaim -ErrorAction Stop
                            if ($cObj -and $cObj.PSObject.Properties['model'] -and $cObj.model) {
                                $rm = ([string]$cObj.model).Trim()
                                if ($rm) { $runningModels[$tid] = $rm }
                            }
                        }
                    } catch {} finally {
                        if ($sr) { try { $sr.Dispose() } catch {} }
                        if ($fs) { try { $fs.Dispose() } catch {} }
                    }
                }
            }
            # 위임 카드가 보이는 Claude 토큰(본 세션 · 서브 합계)은 claude_usage 에 얼려 둔 JSON 을 쓴다
            for ($i = 0; $i -lt $allIds.Count; $i += 500) {
                $chunk = @($allIds[$i..([math]::Min($i + 499, $allIds.Count - 1))])
                $marks = (@($chunk | ForEach-Object { '?' }) -join ',')
                try {
                    foreach ($cu in $db.Query("SELECT task_id, json FROM claude_usage WHERE task_id IN ($marks)", [object[]]$chunk)) {
                        if ($cu['json']) { try { $claudeUsageMap[[string]$cu['task_id']] = (ConvertFrom-Json -InputObject ([string]$cu['json'])) } catch {} }
                    }
                } catch {}
            }
            if ($allIds.Count -gt 0 -and (Get-Command Get-TaskModelsForIds -ErrorAction SilentlyContinue)) {
                $taskModelsMap = Get-TaskModelsForIds $db ([string[]]@($allIds.ToArray()))
            }
            if (Get-Command Get-LatestSubQuotas -ErrorAction SilentlyContinue) {
                try { $subQuotasMap = Get-LatestSubQuotas $db } catch { $subQuotasMap = @{} }
            }
        } finally { $db.Dispose() }
    }

    $agyInternal = $null
    if ((Test-Path -LiteralPath $DbPath) -and (Get-Command Get-AgyTaskEstimatesInternal -ErrorAction SilentlyContinue)) {
        try { $agyInternal = Get-AgyTaskEstimatesInternal $DbPath $RuntimeDir $evalNow } catch { $agyInternal = $null }
    }
    $claudeInternal = $null
    if (($RuntimeDir -or $ProjectsDir) -and (Get-Command Get-ClaudeLimitsEstimatesInternal -ErrorAction SilentlyContinue)) {
        try { $claudeInternal = Get-ClaudeLimitsEstimatesInternal $RuntimeDir $ProjectsDir $evalNow } catch { $claudeInternal = $null }
    }
    $agyCostCfg = if (Get-Command Get-AgyQuotaCostConfig -ErrorAction SilentlyContinue) { Get-AgyQuotaCostConfig } else { $null }
    $claudeCostCfg = if (Get-Command Get-ClaudeQuotaCostConfig -ErrorAction SilentlyContinue) { Get-ClaudeQuotaCostConfig } else { $null }
    $ctxWinCfg = Get-AgyContextWindowConfig

    $parseTsUtc = {
        param([string]$s)
        if (-not $s) { return $null }
        $dt = [datetime]::MinValue
        if ($s -match '(Z|[+-]\d{2}:?\d{2})$') {
            $st = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
            if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $st, [ref]$dt)) { return $dt.ToUniversalTime() }
        } else {
            if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$dt)) { return $dt.ToUniversalTime() }
        }
        return $null
    }
    $tryDblVal = {
        param($v)
        if ($null -eq $v -or ($v -is [bool])) { return @{ Ok = $false; Val = 0.0 } }
        $d = 0.0
        if ([double]::TryParse(([string]$v).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            if (-not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)) { return @{ Ok = $true; Val = $d } }
        }
        return @{ Ok = $false; Val = 0.0 }
    }
    $buildQuotaSide = {
        param([double]$CostUnits, [long]$RawTokens, $AtEst, $MeasuredObj = $null, $EstTokens = $null)
        if ($null -eq $AtEst) { return $null }
        $estTokVal = if ($null -ne $EstTokens) { [long]$EstTokens } else { $RawTokens }
        $side = [ordered]@{
            raw_tokens = $RawTokens
            est_tokens = $estTokVal
            cost_units = [math]::Round($CostUnits, 2)
        }
        $hasAny = $false
        if ($null -ne $AtEst.five_hour -and $AtEst.five_hour.est_cost -gt 0) {
            $fhSrc = $AtEst.five_hour
            $fh = [ordered]@{
                est         = [long]$fhSrc.est
                est_cost    = [long]$fhSrc.est_cost
                five_points = [int]$fhSrc.five_points
                share_pct   = $(if ($CostUnits -gt 0.0) { [math]::Round((100.0 * $CostUnits / [double]$fhSrc.est_cost), 2) } else { 0.0 })
            }
            if ($fhSrc.Contains("initial") -and $fhSrc.initial) { $fh["initial"] = $true }
            if ($fhSrc.Contains("backfill") -and $fhSrc.backfill) {
                $fh["backfill"] = $true
                if ($fhSrc.Contains("estimated_at")) { $fh["estimated_at"] = [string]$fhSrc.estimated_at }
            }
            $side["five_hour"] = $fh
            $hasAny = $true
        }
        if ($null -ne $AtEst.weekly -and $AtEst.weekly.est_cost -gt 0) {
            $wkSrc = $AtEst.weekly
            $wk = [ordered]@{
                est       = [long]$wkSrc.est
                est_cost  = [long]$wkSrc.est_cost
                share_pct = $(if ($CostUnits -gt 0.0) { [math]::Round((100.0 * $CostUnits / [double]$wkSrc.est_cost), 2) } else { 0.0 })
            }
            if ($wkSrc.Contains("initial") -and $wkSrc.initial) { $wk["initial"] = $true }
            if ($wkSrc.Contains("backfill") -and $wkSrc.backfill) {
                $wk["backfill"] = $true
                if ($wkSrc.Contains("estimated_at")) { $wk["estimated_at"] = [string]$wkSrc.estimated_at }
            }
            $side["weekly"] = $wk
            $hasAny = $true
        }
        if ($null -ne $AtEst.sessions) {
            $side["sessions"] = $AtEst.sessions
            $hasAny = $true
        }
        if ($null -ne $MeasuredObj) {
            $side["measured"] = $MeasuredObj
        }
        if (-not $hasAny) { return $null }
        return $side
    }

    $items = New-Object System.Collections.ArrayList
    foreach ($r in $rows) {
        $isAgyCaller = ([string]$r['session']).StartsWith('agy:')
        $rowMode = [string]$r['mode']
        if ($normClient) {
            if ($normClient -eq 'claude' -and $isAgyCaller) { continue }
            elseif ($normClient -eq 'agy' -and -not $isAgyCaller) { continue }
            elseif ($normClient -eq 'claude_direct' -and ($isAgyCaller -or $rowMode -ne 'direct')) { continue }
            elseif ($normClient -eq 'agy_direct' -and (-not $isAgyCaller -or $rowMode -ne 'direct')) { continue }
            elseif ($normClient -eq 'agy_delegate' -and $rowMode -ne 'delegate') { continue }
        }
        $rawSrcModel = [string]$r['claude_model']
        $srcClient = if ($isAgyCaller) { "antigravity" } else { "" }
        $srcModel = if ($isAgyCaller) { $rawSrcModel } else { "" }
        $srcLabel = ""
        if ($isAgyCaller) {
            $claude = ""
            $effort = ""
            $claudeLabel = ""
            $srcShort = if ($rawSrcModel -match '^claude-') { ConvertTo-AgyUsageShortModel $rawSrcModel } elseif ($rawSrcModel) { ConvertTo-AgyUsageAgyShort $rawSrcModel } else { "Antigravity" }
            $srcLabel = $srcShort
        } else {
            $claude = ConvertTo-AgyUsageShortModel $rawSrcModel
            $effort = if ($r.ContainsKey('claude_effort') -and $null -ne $r['claude_effort']) { [string]$r['claude_effort'] } else { "" }
            $claudeLabel = ConvertTo-AgyUsageClaudeLabel $claude $effort
        }
        $agentRaw = if ($r.ContainsKey('agent_model') -and $null -ne $r['agent_model']) { [string]$r['agent_model'] } else { "" }
        $agent = ConvertTo-AgyUsageShortModel $agentRaw
        $agentEffort = if ($r.ContainsKey('agent_effort') -and $null -ne $r['agent_effort']) { [string]$r['agent_effort'] } else { "" }
        $agentLabel = ConvertTo-AgyUsageClaudeLabel $agent $agentEffort
        $agy = [string]$r['agy_models']
        if ([string]$r['mode'] -eq 'delegate' -and -not $agy -and $runningModels.Count -gt 0) {
            $rmList = New-Object System.Collections.ArrayList
            foreach ($tid in ([string]$r['task_ids'] -split ',')) {
                if ($tid -and $runningModels.ContainsKey($tid)) {
                    $rm = $runningModels[$tid]
                    if ($rm -and ($rmList -notcontains $rm)) { [void]$rmList.Add($rm) }
                }
            }
            if ($rmList.Count -gt 0) { $agy = $rmList -join ',' }
        }
        $agyShort = ConvertTo-AgyUsageAgyShort $agy
        $rowTaskIds = @(([string]$r['task_ids'] -split ',') | Where-Object { $_ })
        $combo = if ([string]$r['mode'] -eq 'delegate') {
            $left = if ($isAgyCaller) { $(if ($srcLabel) { $srcLabel } else { 'Antigravity' }) } elseif ($claudeLabel) { $claudeLabel } else { '?' }
            if ($agentLabel) { $left = "{0} › {1}" -f $left, $agentLabel }
            $comboRight = if ($agyShort) {
                $agyShort
            } else {
                $nTasks = $rowTaskIds.Count
                $tOk = if ($null -eq $r['task_ok'] -or $r['task_ok'] -is [System.DBNull]) { [long]0 } else { [long]$r['task_ok'] }
                $tFail = if ($null -eq $r['task_fail'] -or $r['task_fail'] -is [System.DBNull]) { [long]0 } else { [long]$r['task_fail'] }
                $tCancel = if ($null -eq $r['task_cancel'] -or $r['task_cancel'] -is [System.DBNull]) { [long]0 } else { [long]$r['task_cancel'] }
                if ($nTasks -ge 1 -and $tOk -eq 0 -and ($tFail + $tCancel) -eq $nTasks) {
                    $statusTag = if ($tFail -eq 0) { '(취소)' } elseif ($tCancel -eq 0) { '(실패)' } else { '(실패 · 취소)' }
                    $failModels = New-Object System.Collections.ArrayList
                    $seenFailModels = New-Object System.Collections.ArrayList
                    foreach ($tid in $rowTaskIds) {
                        $ti = $taskInfo[$tid]
                        if (-not $ti) { continue }
                        $m = ([string]$ti['model']).Trim()
                        $isQuestionModel = $false
                        if (-not $m -and $ti['tried_models']) {
                            $chain = @(([string]$ti['tried_models']) -split '->' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                            if ($chain.Count -gt 0) {
                                $m = $chain[$chain.Count - 1]
                            }
                        }
                        if (-not $m -and $ti['question']) {
                            foreach ($line in ([string]$ti['question'] -split '\r?\n')) {
                                if ($line -match '^\s*@model:\s*(\S+)') {
                                    $m = $Matches[1]
                                    $isQuestionModel = $true
                                    break
                                }
                            }
                        }
                        if ($m -and ($seenFailModels -cnotcontains $m)) {
                            [void]$seenFailModels.Add($m)
                            [void]$failModels.Add(@{ value = $m; isQuestion = $isQuestionModel })
                        }
                    }
                    $failShortParts = @(
                        foreach ($fm in $failModels) {
                            if (-not $fm.isQuestion -or $fm.value -match '^gemini-') {
                                ConvertTo-AgyUsageAgyShort $fm.value
                            } else {
                                $fm.value
                            }
                        }
                    ) | Where-Object { $_ }
                    $failShort = $failShortParts -join ', '
                    if ($failShort) { "{0} {1}" -f $failShort, $statusTag } else { $statusTag }
                } else {
                    '?'
                }
            }
            "{0} → {1}" -f $left, $comboRight
        } elseif ($isAgyCaller) {
            $(if ($srcLabel) { $srcLabel } else { 'Antigravity' })
        } else {
            if ($claudeLabel) { $claudeLabel } elseif ([long]$r['calls'] -eq 0) { '(응답 없음)' } else { '?' }
        }
        # 각 위임 작업 중 한도 · 과부하로 앞 모델이 실패하고 다른 모델로 넘어간 경우, 그 실패한 모델의 짧은 이름 목록(성공한 작업만 센다)
        $needRowDetail = ($RowLimit -le 0 -or $items.Count -lt $RowLimit)
        [string[]]$agyFailed = @()
        if ($needRowDetail) {
            $failedList = New-Object System.Collections.ArrayList
            foreach ($tid in $rowTaskIds) {
                $ti = $taskInfo[$tid]
                if ($ti -and ([string]$ti['status']).ToUpperInvariant() -eq 'OK' -and $ti['tried_models']) {
                    $rawChain = @(([string]$ti['tried_models']) -split '\s*->\s*' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    if ($rawChain.Count -gt 1) {
                        $used = [string]$ti['model']
                        $usedIdx = $rawChain.IndexOf($used)
                        $earlier = if ($usedIdx -gt 0) {
                            $rawChain[0..($usedIdx - 1)]
                        } elseif ($usedIdx -lt 0) {
                            $rawChain[0..($rawChain.Count - 2)]
                        } else {
                            @()
                        }
                        foreach ($em in $earlier) {
                            $sn = ConvertTo-AgyUsageAgyShort $em
                            if ($sn) { [void]$failedList.Add($sn) }
                        }
                    }
                }
            }
            $agyFailed = [string[]]@($failedList | Select-Object -Unique)
        }
        $qRealMap = @{}
        foreach ($tid in $rowTaskIds) {
            if ($taskModelsMap.ContainsKey($tid)) {
                foreach ($tm in @($taskModelsMap[$tid])) {
                    $mName = [string]$tm.model
                    if (-not $mName) { continue }
                    if (-not $qRealMap.ContainsKey($mName)) {
                        $qRealMap[$mName] = @{ model = $mName; input = [int64]0; cache = [int64]0; output = [int64]0; thinking = [int64]0; total = [int64]0; steps = 0 }
                    }
                    $qr = $qRealMap[$mName]
                    $qr.input += [int64]$tm.input
                    $qr.cache += [int64]$tm.cache
                    $qr.output += [int64]$tm.output
                    $qr.thinking += [int64]$tm.thinking
                    $qr.total += ([int64]$tm.input + [int64]$tm.output)
                    $qr.steps += [int]$tm.steps
                }
            }
        }
        $qRealModels = @($qRealMap.Values | Sort-Object -Property @{ Expression = { $_.total }; Descending = $true }, @{ Expression = { $_.model }; Ascending = $true } | ForEach-Object {
            [pscustomobject][ordered]@{
                model    = [string]$_.model
                short    = (ConvertTo-AgyUsageAgyShort ([string]$_.model))
                total    = [int64]$_.total
                input    = [int64]$_.input
                cache    = [int64]$_.cache
                output   = [int64]$_.output
                thinking = [int64]$_.thinking
                steps    = [int]$_.steps
            }
        })

        $qIn = [long]$r['in_tokens']; $qCc = [long]$r['cc_tokens']; $qCr = [long]$r['cr_tokens']; $qOut = [long]$r['out_tokens']
        $qCc1hRaw = if ($r.ContainsKey('cc1h_tokens') -and $null -ne $r['cc1h_tokens'] -and -not ($r['cc1h_tokens'] -is [System.DBNull])) { [long]$r['cc1h_tokens'] } else { $null }
        $qCc1h = if ($null -ne $qCc1hRaw) { $qCc1hRaw } else { [long]0 }
        $qCallerTok = $qIn + $qOut
        $qClaudeTok = if ($isAgyCaller) { $null } else { ($qIn + $qCc + $qOut) }
        $qClaudeModels = if (-not $isAgyCaller -and $qClaudeTok -gt 0) {
            @([pscustomobject][ordered]@{
                model = [string]$r['claude_model']
                short = $(if ($claude) { $claude } else { 'Claude' })
                total = [int64]$qClaudeTok
            })
        } else { @() }

        $tokensObj = $null
        $qQuota = [ordered]@{}
        if ($needRowDetail) {
            $tkMainList = New-Object System.Collections.ArrayList; $tkSubList = New-Object System.Collections.ArrayList
            $tkSub = $null; $tkHasSub = $false; $tkClaude = $null; $ctxSubModel = ""
            $ctxMainTok = [int64]0
            if ($null -ne $r['ctx_tokens'] -and -not ($r['ctx_tokens'] -is [System.DBNull])) { [int64]::TryParse([string]$r['ctx_tokens'], [ref]$ctxMainTok) | Out-Null }
            $ctxMainModel = if ($null -ne $r['ctx_model'] -and -not ($r['ctx_model'] -is [System.DBNull])) { [string]$r['ctx_model'] } else { "" }
            if (-not $isAgyCaller) {
                # 질문 하나의 모든 토큰(위임 카드와 같은 항목): agy 는 작업별 실제 모델 합, Claude 는 본 세션 · 서브
                # 장부 total 은 cache_read 를 제외한 input + cache_write + output 으로 통일한다.
                $sumU = { param($List) $o = [ordered]@{ total = [int64]0; calls = [int64]0; input = [int64]0; cache_write = [int64]0; cache_write_1h = [int64]0; cache_read = [int64]0; output = [int64]0 }
                    foreach ($u in @($List)) { if ($null -eq $u) { continue }
                        foreach ($pair in @(@('calls','calls'), @('input','in'), @('cache_write','cache_write'), @('cache_write_1h','cache_write_1h'), @('cache_read','cache_read'), @('output','out'))) {
                            $pv = $u.PSObject.Properties[$pair[1]]; if ($null -ne $pv -and $null -ne $pv.Value) { $o[$pair[0]] += [int64]$pv.Value } } }
                    $o['total'] = [int64]($o['input'] + $o['cache_write'] + $o['output'])
                    return $o }
                foreach ($tid in $rowTaskIds) {
                    if (-not $claudeUsageMap.ContainsKey($tid)) { continue }
                    $cuo = $claudeUsageMap[$tid]
                    if ($null -ne $cuo.PSObject.Properties['main'] -and $null -ne $cuo.main) { [void]$tkMainList.Add($cuo.main) }
                    if ($null -ne $cuo.PSObject.Properties['sub'] -and $null -ne $cuo.sub) { [void]$tkSubList.Add($cuo.sub) }
                }
                $usedUqFallback = $false
                $tkMain = if ($tkMainList.Count -eq 1) {
                    & $sumU $tkMainList
                } elseif ($tkMainList.Count -gt 1) {
                    if (($qIn + $qCc + $qCr + $qOut) -gt 0) {
                        $usedUqFallback = $true
                        [ordered]@{ total = [int64]($qIn + $qCc + $qOut); calls = [int64]$r['calls']; input = [int64]$qIn; cache_write = [int64]$qCc; cache_write_1h = [int64]$qCc1h; cache_read = [int64]$qCr; output = [int64]$qOut }
                    } else {
                        & $sumU @($tkMainList[0])
                    }
                } else {
                    $usedUqFallback = $true
                    [ordered]@{ total = [int64]($qIn + $qCc + $qOut); calls = [int64]$r['calls']; input = [int64]$qIn; cache_write = [int64]$qCc; cache_write_1h = [int64]$qCc1h; cache_read = [int64]$qCr; output = [int64]$qOut }
                }
                $tkSub = if ($tkSubList.Count -gt 0) { & $sumU $tkSubList } else { $null }
                $tkHasSub = ($null -ne $tkSub -and ($tkSub.total -gt 0 -or $tkSub.calls -gt 0))
                $hasModelTokensCol = ($r.ContainsKey('model_tokens') -and $null -ne $r['model_tokens'] -and -not ($r['model_tokens'] -is [System.DBNull]) -and -not [string]::IsNullOrWhiteSpace([string]$r['model_tokens']))
                if ($usedUqFallback -and $hasModelTokensCol -and $tkHasSub) {
                    $tkMain['calls'] = [Math]::Max([int64]0, [int64]($tkMain['calls'] - $tkSub['calls']))
                    $tkMain['input'] = [Math]::Max([int64]0, [int64]($tkMain['input'] - $tkSub['input']))
                    $tkMain['cache_write'] = [Math]::Max([int64]0, [int64]($tkMain['cache_write'] - $tkSub['cache_write']))
                    $tkMain['cache_write_1h'] = [Math]::Max([int64]0, [int64]($tkMain['cache_write_1h'] - $tkSub['cache_write_1h']))
                    $tkMain['cache_read'] = [Math]::Max([int64]0, [int64]($tkMain['cache_read'] - $tkSub['cache_read']))
                    $tkMain['output'] = [Math]::Max([int64]0, [int64]($tkMain['output'] - $tkSub['output']))
                    $tkMain['total'] = [int64]($tkMain['input'] + $tkMain['cache_write'] + $tkMain['output'])
                }
                # 컨텍스트: 본 세션은 수집기가 질문마다 저장한 값, 서브는 위임별 Claude 토큰 JSON 의 가장 큰 호출
                $mkCtx = { param([int64]$Tok, [string]$Model, $WinMap)
                    if ($Tok -le 0) { return $null }
                    return [pscustomobject][ordered]@{ tokens = $Tok; model = $Model; window = (Resolve-AgyContextWindow $WinMap $Model) } }
                $ctxSubTok = [int64]0
                foreach ($sj in $tkSubList) {
                    $sc = $sj.PSObject.Properties['ctx']
                    if ($null -ne $sc -and $null -ne $sc.Value -and [int64]$sc.Value -gt $ctxSubTok) {
                        $ctxSubTok = [int64]$sc.Value
                        $sm = $sj.PSObject.Properties['ctx_model']; $ctxSubModel = if ($null -ne $sm -and $null -ne $sm.Value) { [string]$sm.Value } else { "" }
                    }
                }
                $tkClaudeCtx = [pscustomobject][ordered]@{ main = (& $mkCtx $ctxMainTok $ctxMainModel $ctxWinCfg.claude); sub = (& $mkCtx $ctxSubTok $ctxSubModel $ctxWinCfg.claude) }
                $tkClaude = [pscustomobject][ordered]@{
                    context        = $tkClaudeCtx
                    total          = [int64]($tkMain.total + $(if ($tkHasSub) { $tkSub.total } else { 0 }))
                    input          = [int64]($tkMain.input + $(if ($tkHasSub) { $tkSub.input } else { 0 }))
                    cache_write    = [int64]($tkMain.cache_write + $(if ($tkHasSub) { $tkSub.cache_write } else { 0 }))
                    cache_write_1h = [int64]($tkMain.cache_write_1h + $(if ($tkHasSub) { $tkSub.cache_write_1h } else { 0 }))
                    cache_read     = [int64]($tkMain.cache_read + $(if ($tkHasSub) { $tkSub.cache_read } else { 0 }))
                    output         = [int64]($tkMain.output + $(if ($tkHasSub) { $tkSub.output } else { 0 }))
                    main           = [pscustomobject]$tkMain
                    sub            = $(if ($tkHasSub) { [pscustomobject]$tkSub } else { $null })
                }
            }
            $qCallerModels = @()
            if ($isAgyCaller -and $r.ContainsKey('model_tokens') -and $null -ne $r['model_tokens'] -and -not ($r['model_tokens'] -is [System.DBNull])) {
                $mtRaw = ([string]$r['model_tokens']).Trim()
                if ($mtRaw) {
                    try {
                        $mtParsed = @((ConvertFrom-Json -InputObject $mtRaw -ErrorAction Stop) | ForEach-Object { $_ })
                        $mtList = New-Object System.Collections.ArrayList
                        foreach ($me in $mtParsed) {
                            if ($null -eq $me -or -not $me.model) { continue }
                            $mIn = [int64]$me.input
                            $mCa = [int64]$me.cache
                            $mOu = [int64]$me.output
                            $mCl = if ($me.PSObject.Properties['calls'] -and $null -ne $me.calls) { [int]$me.calls } else { 0 }
                            [void]$mtList.Add([pscustomobject][ordered]@{
                                model    = [string]$me.model
                                input    = $mIn
                                cache    = $mCa
                                output   = $mOu
                                thinking = [int64]0
                                total    = [int64]($mIn + $mOu)
                                calls    = $mCl
                            })
                        }
                        if ($mtList.Count -gt 0) { $qCallerModels = @($mtList.ToArray()) }
                    } catch {}
                }
            }
            if ($isAgyCaller -and [string]$r['mode'] -ne 'delegate') {
                $tkAgyIn = $qIn; $tkAgyCache = $qCr; $tkAgyOut = $qOut; $tkAgyThink = [int64]0
                $tkAgyCtx = if ($ctxMainTok -gt 0) { $ctxMainTok } else { $null }
                $tkAgyCtxModel = if ($null -ne $tkAgyCtx) { $ctxMainModel } else { "" }
                $tkAgyModels = @()
                if ($qCallerModels.Count -gt 0) {
                    $tkAgyModels = @($qCallerModels)
                    if ($qRealModels.Count -eq 0) {
                        $qRealModels = @($qCallerModels | ForEach-Object {
                            [pscustomobject][ordered]@{
                                model    = [string]$_.model
                                short    = (ConvertTo-AgyUsageAgyShort ([string]$_.model))
                                total    = [int64]$_.total
                                input    = [int64]$_.input
                                cache    = [int64]$_.cache
                                output   = [int64]$_.output
                                thinking = [int64]0
                                steps    = [int]$_.calls
                            }
                        })
                    }
                } elseif ($qCallerTok -gt 0 -or [long]$r['calls'] -gt 0) {
                    $mId = if ($rawSrcModel) { $rawSrcModel } else { 'antigravity' }
                    $tkAgyModels = @([pscustomobject][ordered]@{ model = $mId; input = $qIn; cache = $qCr; output = $qOut; thinking = [int64]0; total = $qCallerTok; calls = [int]$r['calls'] })
                    if ($qRealModels.Count -eq 0) {
                        $qRealModels = @([pscustomobject][ordered]@{
                            model    = $mId
                            short    = (ConvertTo-AgyUsageAgyShort $mId)
                            total    = [int64]$qCallerTok
                            input    = [int64]$qIn
                            cache    = [int64]$qCr
                            output   = [int64]$qOut
                            thinking = [int64]0
                            steps    = [int]$r['calls']
                        })
                    }
                }
                $tkAgy = [ordered]@{
                    total = [int64]($tkAgyIn + $tkAgyOut); input = $tkAgyIn; cache = $tkAgyCache; output = $tkAgyOut; thinking = $tkAgyThink
                    context = $tkAgyCtx; context_model = $(if ($null -ne $tkAgyCtx) { $tkAgyCtxModel } else { $null })
                    context_window = $(if ($null -ne $tkAgyCtx) { Resolve-AgyContextWindow $ctxWinCfg.agy $tkAgyCtxModel } else { $null })
                    models = [object[]]$tkAgyModels
                }
            } else {
                $tkAgyModels = @($qRealModels | ForEach-Object { [pscustomobject][ordered]@{ model = $_.model; input = $_.input; cache = $_.cache; output = $_.output; thinking = $_.thinking; total = $_.total } })
                $tkAgyIn = [int64]0; $tkAgyCache = [int64]0; $tkAgyOut = [int64]0; $tkAgyThink = [int64]0
                foreach ($m in $tkAgyModels) { $tkAgyIn += $m.input; $tkAgyCache += $m.cache; $tkAgyOut += $m.output; $tkAgyThink += $m.thinking }
                if ($rowTaskIds.Count -gt 0) {
                    foreach ($tid in $rowTaskIds) {
                        if ($taskModelsMap.ContainsKey($tid) -and @($taskModelsMap[$tid]).Count -gt 0) { continue }
                        $ti = $taskInfo[$tid]; if (-not $ti) { continue }
                        $fi = & $tryDblVal $ti['input_tokens']; $fo = & $tryDblVal $ti['output_tokens']
                        $addedIo = $false
                        if ($fi.Ok -and $fi.Val -gt 0) { $tkAgyIn += [int64]$fi.Val; $addedIo = $true }
                        if ($fo.Ok -and $fo.Val -gt 0) { $tkAgyOut += [int64]$fo.Val; $addedIo = $true }
                        if (-not $addedIo) {
                            $ft = & $tryDblVal $ti['total_tokens']
                            if ($ft.Ok -and $ft.Val -gt 0) { $tkAgyIn += [int64]$ft.Val }
                        }
                    }
                }
                # 컨텍스트 = 이 질문의 위임들 가운데 가장 컸던 값(없으면 null)
                $tkAgyCtx = $null; $tkAgyCtxModel = ""; $tkAgyCtxSize = $null
                foreach ($tid in $rowTaskIds) {
                    $ti = $taskInfo[$tid]; if (-not $ti) { continue }
                    $cv = $ti['context_tokens']
                    if ($null -ne $cv -and -not ($cv -is [System.DBNull])) {
                        $cl = [int64]0
                        if ([int64]::TryParse([string]$cv, [ref]$cl) -and $cl -gt 0 -and ($null -eq $tkAgyCtx -or $cl -gt $tkAgyCtx)) {
                            $tkAgyCtx = $cl
                            $tkAgyCtxModel = [string]$ti['model']
                            $tkAgyCtxSize = $null
                            $csv = if ($ti.ContainsKey('context_size')) { $ti['context_size'] } else { $null }
                            if ($null -ne $csv -and -not ($csv -is [System.DBNull])) {
                                $csl = [int64]0
                                if ([int64]::TryParse([string]$csv, [ref]$csl) -and $csl -gt 0) { $tkAgyCtxSize = $csl }
                            }
                        }
                    }
                }
                if ($isAgyCaller -and $qCallerTok -gt 0) {
                    $tkAgyIn += $qIn; $tkAgyCache += $qCr; $tkAgyOut += $qOut
                }
                $tkAgyCtxWindow = if ($null -ne $tkAgyCtx) {
                    if ($null -ne $tkAgyCtxSize -and $tkAgyCtxSize -gt 0) { $tkAgyCtxSize } else { Resolve-AgyContextWindow $ctxWinCfg.agy $tkAgyCtxModel }
                } else {
                    $null
                }
                $tkAgy = [ordered]@{
                    total = [int64]($tkAgyIn + $tkAgyOut); input = $tkAgyIn; cache = $tkAgyCache; output = $tkAgyOut; thinking = $tkAgyThink
                    context = $tkAgyCtx; context_model = $(if ($null -ne $tkAgyCtx) { $tkAgyCtxModel } else { $null })
                    context_window = $tkAgyCtxWindow
                    models = [object[]]$tkAgyModels
                }
                if ($isAgyCaller -and $qCallerTok -gt 0) {
                    $tkAgy["caller"] = [pscustomobject][ordered]@{
                        model          = $rawSrcModel
                        calls          = [long]$r['calls']
                        input          = $qIn
                        cache          = $qCr
                        output         = $qOut
                        total          = $qCallerTok
                        context        = $(if ($ctxMainTok -gt 0) { $ctxMainTok } else { $null })
                        context_model  = $(if ($ctxMainTok -gt 0) { $ctxMainModel } else { $null })
                        context_window = $(if ($ctxMainTok -gt 0) { Resolve-AgyContextWindow $ctxWinCfg.agy $ctxMainModel } else { $null })
                    }
                }
            }
            $tokensObj = [pscustomobject][ordered]@{ agy = [pscustomobject]$tkAgy; claude = $tkClaude }

            $qEndUtc = & $parseTsUtc ([string]$r['end_ts'])
            if ($null -eq $qEndUtc) { $qEndUtc = & $parseTsUtc ([string]$r['q_ts']) }
            if ($null -eq $qEndUtc) { $qEndUtc = $evalNow }

            if (-not $isAgyCaller -and $null -ne $claudeInternal -and (Get-Command Get-LimitsEstimateAtTime -ErrorAction SilentlyContinue)) {
                $cRawAll = 0L
                $cCost = 0.0
                $usedClaudeMt = $false
                if ($r.ContainsKey('model_tokens') -and $null -ne $r['model_tokens'] -and -not ($r['model_tokens'] -is [System.DBNull])) {
                    $cmtRaw = ([string]$r['model_tokens']).Trim()
                    if ($cmtRaw -and $null -ne $claudeCostCfg -and (Get-Command Get-ClaudeMessageCostUnits -ErrorAction SilentlyContinue)) {
                        try {
                            $cmtParsed = @((ConvertFrom-Json -InputObject $cmtRaw -ErrorAction Stop) | ForEach-Object { $_ })
                            foreach ($me in $cmtParsed) {
                                if ($null -eq $me -or -not $me.model) { continue }
                                $mIn = [int64]$me.input
                                $mCc = if ($me.PSObject.Properties['cc'] -and $null -ne $me.cc) { [int64]$me.cc } else { 0L }
                                $mCc1h = if ($me.PSObject.Properties['cc1h'] -and $null -ne $me.cc1h) { [int64]$me.cc1h } else { 0L }
                                $mCr = [int64]$me.cache
                                $mOut = [int64]$me.output
                                $mTot = $mIn + $mCc + $mCr + $mOut
                                if ($mTot -gt 0) {
                                    $cRawAll += $mTot
                                    $cCost += Get-ClaudeMessageCostUnits ([string]$me.model) ([double]$mIn) ([double]$mCc) ([double]$mCr) ([double]$mOut) $claudeCostCfg ([double]$mCc1h)
                                    $usedClaudeMt = $true
                                }
                            }
                        } catch { $usedClaudeMt = $false; $cRawAll = 0L; $cCost = 0.0 }
                    }
                }
                if (-not $usedClaudeMt) {
                    $cRawAll = $qIn + $qCc + $qCr + $qOut
                    $cCost = if ($cRawAll -gt 0 -and $null -ne $claudeCostCfg -and (Get-Command Get-ClaudeMessageCostUnits -ErrorAction SilentlyContinue)) {
                        Get-ClaudeMessageCostUnits ([string]$r['claude_model']) ([double]$qIn) ([double]$qCc) ([double]$qCr) ([double]$qOut) $claudeCostCfg ([double]$qCc1h)
                    } else { 0.0 }
                    if ($tkHasSub) {
                        $subRaw = [int64]($tkSub.input + $tkSub.cache_write + $tkSub.cache_read + $tkSub.output)
                        $cRawAll += $subRaw
                        if ($subRaw -gt 0 -and $null -ne $claudeCostCfg -and (Get-Command Get-ClaudeMessageCostUnits -ErrorAction SilentlyContinue)) {
                            $subCostModel = if ($ctxSubModel) { $ctxSubModel } elseif ($agentRaw) { $agentRaw } else { [string]$r['claude_model'] }
                            $subCc1h = if ($tkSub.Contains('cache_write_1h') -and $null -ne $tkSub['cache_write_1h']) { [double]$tkSub['cache_write_1h'] } else { 0.0 }
                            $cCost += Get-ClaudeMessageCostUnits $subCostModel ([double]$tkSub.input) ([double]$tkSub.cache_write) ([double]$tkSub.cache_read) ([double]$tkSub.output) $claudeCostCfg $subCc1h
                        }
                    }
                }
                $cAtEst = Get-LimitsEstimateAtTime $claudeInternal.Timeline $claudeInternal.WeekGroups $qEndUtc
                $cSide = & $buildQuotaSide $cCost $cRawAll $cAtEst $null
                if ($null -ne $cSide) { $qQuota["claude"] = $cSide }
            }

            $callerAgyCost = 0.0
            $callerAgyRaw = 0L
            if ($isAgyCaller -and $qCallerTok -gt 0) {
                $callerAgyRaw = $qIn + $qCr + $qOut
                if ($null -ne $agyCostCfg -and (Get-Command Get-AgyTaskCostUnits -ErrorAction SilentlyContinue)) {
                    $mId = if ($rawSrcModel) { $rawSrcModel } else { 'antigravity' }
                    $cModels = if ($qCallerModels.Count -gt 0) { $qCallerModels } else { @([pscustomobject]@{ model = $mId; input = $qIn; cache = $qCr; output = $qOut }) }
                    $cInf = @{ Model = $mId; InputTokens = [double]$qIn; OutputTokens = [double]$qOut; HasInOut = $true; TotalTokens = [double]$qCallerTok }
                    $callerAgyCost = Get-AgyTaskCostUnits $cInf $cModels $agyCostCfg
                }
            }

            if ([string]$r['mode'] -eq 'delegate' -and $rowTaskIds.Count -gt 0 -and $null -ne $agyInternal -and (Get-Command Get-LimitsEstimateAtTime -ErrorAction SilentlyContinue)) {
                $qAgyCost = $callerAgyCost
                $qAgyRaw = $callerAgyRaw
                $qAgyEstTok = $callerAgyRaw
                $agyRefUtc = $qEndUtc
                $qMeasured = $null
                $hasPrimaryAgyUsage = ($callerAgyCost -gt 0.0)
                foreach ($tid in $rowTaskIds) {
                    $ti = $taskInfo[$tid]
                    $tiAcct = if ($ti -and $ti['account']) { ([string]$ti['account']).Trim().ToLowerInvariant() } else { "primary" }
                    if ($tiAcct -ne "primary") { continue }
                    $hasPrimaryAgyUsage = $true
                    if ($ti) {
                        $inR = & $tryDblVal $ti['input_tokens']
                        $outR = & $tryDblVal $ti['output_tokens']
                        $totR = & $tryDblVal $ti['total_tokens']
                        $inV = if ($inR.Ok -and $inR.Val -gt 0.0) { $inR.Val } else { 0.0 }
                        $outV = if ($outR.Ok -and $outR.Val -gt 0.0) { $outR.Val } else { 0.0 }
                        $hasIO = (($inR.Ok -or $outR.Ok) -and ($inV + $outV -gt 0.0))
                        $totV = if ($totR.Ok -and $totR.Val -gt 0.0) { $totR.Val } elseif ($hasIO) { $inV + $outV } else { 0.0 }
                        $qAgyRaw += [long][math]::Round($totV)
                        $tModels = if ($taskModelsMap.ContainsKey($tid)) { @($taskModelsMap[$tid]) } else { @() }
                        $tCacheSum = 0.0
                        foreach ($tm in $tModels) {
                            if ($null -eq $tm) { continue }
                            $caR = & $tryDblVal $tm.cache
                            if ($caR.Ok -and $caR.Val -gt 0.0) { $tCacheSum += $caR.Val }
                        }
                        $qAgyEstTok += [long][math]::Round($totV + $tCacheSum)
                        if ($totV -gt 0.0 -and $null -ne $agyCostCfg -and (Get-Command Get-AgyTaskCostUnits -ErrorAction SilentlyContinue)) {
                            $tInf = @{ Model = [string]$ti['model']; InputTokens = $inV; OutputTokens = $outV; HasInOut = $hasIO; TotalTokens = $totV }
                            $qAgyCost += Get-AgyTaskCostUnits $tInf $tModels $agyCostCfg
                        }
                        $tFin = & $parseTsUtc ([string]$ti['timestamp'])
                        if ($null -ne $tFin -and $tFin -gt $agyRefUtc) { $agyRefUtc = $tFin }
                    }
                    if ($agyInternal.Estimates -and $agyInternal.Estimates.ContainsKey($tid)) {
                        $estRec = $agyInternal.Estimates[$tid]
                        if ($estRec -and $estRec.Contains("measured_at")) {
                            $mDt = & $parseTsUtc ([string]$estRec.measured_at)
                            if ($null -ne $mDt -and $mDt -gt $agyRefUtc) { $agyRefUtc = $mDt }
                        }
                        if ($rowTaskIds.Count -eq 1 -and -not $isAgyCaller -and $estRec -and $estRec.Contains("measured")) {
                            $qMeasured = $estRec.measured
                        }
                    }
                }
                if ($hasPrimaryAgyUsage) {
                    $aAtEst = Get-LimitsEstimateAtTime $agyInternal.Timeline $agyInternal.WeekGroups $agyRefUtc
                    $aSide = & $buildQuotaSide $qAgyCost $qAgyRaw $aAtEst $qMeasured $qAgyEstTok
                    if ($null -ne $aSide) { $qQuota["agy"] = $aSide }
                }
            } elseif ($isAgyCaller -and $callerAgyCost -gt 0.0 -and $null -ne $agyInternal -and (Get-Command Get-LimitsEstimateAtTime -ErrorAction SilentlyContinue)) {
                $aAtEst = Get-LimitsEstimateAtTime $agyInternal.Timeline $agyInternal.WeekGroups $qEndUtc
                $aSide = & $buildQuotaSide $callerAgyCost $callerAgyRaw $aAtEst $null $callerAgyRaw
                if ($null -ne $aSide) { $qQuota["agy"] = $aSide }
            }
        }

        $local = $null
        try { $local = ([DateTime]::Parse([string]$r['q_ts'], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToLocalTime() } catch { $local = Get-Date }
        [object[]]$rowTasksOut = @()
        $rowSubAccts = New-Object System.Collections.ArrayList
        $rowFallbacks = New-Object System.Collections.ArrayList
        foreach ($tid in $rowTaskIds) {
            $ti = $taskInfo[$tid]
            if ($ti) {
                $tAc = if ($ti['account']) { ([string]$ti['account']).Trim() } else { "primary" }
                if ($tAc -and $tAc -ne "primary" -and ($rowSubAccts -notcontains $tAc)) { [void]$rowSubAccts.Add($tAc) }
                $tFb = if ($ti['fallback_from']) { ([string]$ti['fallback_from']).Trim() } else { "" }
                if ($tFb -and ($rowFallbacks -notcontains $tFb)) { [void]$rowFallbacks.Add($tFb) }
            }
        }
        if ($needRowDetail -and $rowTaskIds.Count -gt 0) {
            $rowTasksOut = [object[]]@($rowTaskIds | ForEach-Object {
                $ti = $taskInfo[$_]
                $sec = $null
                if ($ti) { $d = [double]0; if ([double]::TryParse([string]$ti['elapsed_sec'], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $sec = [long][math]::Round($d) } }
                $tOut = [ordered]@{
                    id = [string]$_
                    model = $(if ($ti -and $ti['model']) { [string]$ti['model'] } elseif ($runningModels.ContainsKey([string]$_)) { $runningModels[[string]$_] } else { $null })
                    status = $(if ($ti -and $ti['status']) { ([string]$ti['status']).ToUpperInvariant() } else { $null })
                    sec = $sec
                    tried = $(if ($ti -and $ti['tried_models']) { [string]$ti['tried_models'] } else { $null })
                    account = $(if ($ti -and $ti['account']) { [string]$ti['account'] } else { "primary" })
                }
                if ($ti -and $ti['fallback_from']) { $tOut["fallback_from"] = [string]$ti['fallback_from'] }
                [pscustomobject]$tOut
            })
        }
        $rowCrTokens = if ($isAgyCaller) {
            if ([string]$r['mode'] -ne 'delegate' -and ($qCr -gt 0 -or $qCallerTok -gt 0)) { $qCr } else { $null }
        } else { $qCr }
        $rowAgyTokens = if ($isAgyCaller) {
            if ([string]$r['mode'] -ne 'delegate') {
                if ($qCallerTok -gt 0 -or [long]$r['calls'] -gt 0) { [long]$qCallerTok } else { $null }
            } else {
                if ($null -eq $r['agy_tokens']) { $null } else { [long]$r['agy_tokens'] + $qCallerTok }
            }
        } else {
            if ($null -eq $r['agy_tokens']) { $null } else { [long]$r['agy_tokens'] }
        }
        $rowObj = [ordered]@{
            q_ts = [string]$r['q_ts']; end_ts = [string]$r['end_ts']; session = [string]$r['session']; project = [string]$r['project']
            mode = [string]$r['mode']; claude_model = $claude; claude_effort = $effort; claude_label = $claudeLabel
            agent_model = $agent; agent_effort = $agentEffort; agent_label = $agentLabel; agy_models = $agy; combo = $combo
            agy_failed = [string[]]$agyFailed; real_models = [object[]]$qRealModels; claude_models = [object[]]$qClaudeModels
            dur_sec = [long]$r['dur_sec']; calls = [long]$r['calls']
            tokens = $qClaudeTok; cc1h_tokens = $(if ($isAgyCaller) { $null } else { $qCc1hRaw }); cr_tokens = $rowCrTokens
            agy_tokens = $rowAgyTokens
            agy_sec = $(if ($null -eq $r['agy_sec']) { $null } else { [long]$r['agy_sec'] })
            task_ids = [string[]]$rowTaskIds
            tasks = [object[]]$rowTasksOut
            task_ok = [long]$(if ($null -eq $r['task_ok']) { 0 } else { $r['task_ok'] }); task_fail = [long]$(if ($null -eq $r['task_fail']) { 0 } else { $r['task_fail'] }); task_cancel = [long]$(if ($null -eq $r['task_cancel']) { 0 } else { $r['task_cancel'] })
            reason = [string]$r['reason']; preview = [string]$r['preview']; auto = ([long]$r['auto'] -eq 1)
            day = $local.ToString("yyyy-MM-dd")
            tokens_detail = $tokensObj
        }
        if ($isAgyCaller) {
            $rowObj["src_client"] = $srcClient
            $rowObj["src_model"] = $srcModel
            $rowObj["src_label"] = $srcLabel
        }
        if ($rowSubAccts.Count -gt 0) { $rowObj["sub_accounts"] = [string[]]$rowSubAccts.ToArray() }
        if ($rowFallbacks.Count -gt 0) { $rowObj["fallback_from"] = ($rowFallbacks.ToArray() -join ', ') }
        if ($qQuota.Count -gt 0) { $rowObj["quota"] = $qQuota }
        [void]$items.Add([pscustomobject]$rowObj)
    }

    $buildByMode = {
        param($List)
        $bm = [ordered]@{}
        foreach ($mode in @('direct', 'delegate', 'chat')) {
            $set = @($List | Where-Object { $_.mode -eq $mode })
            $bm[$mode] = [ordered]@{
                count = $set.Count
                dur_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.dur_sec })); dur_sum = (Get-AgyUsageSum @($set | ForEach-Object { $_.dur_sec }))
                tokens_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.tokens })); tokens_sum = (Get-AgyUsageSum @($set | ForEach-Object { $_.tokens }))
                cr_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.cr_tokens })); cr_sum = (Get-AgyUsageSum @($set | ForEach-Object { $_.cr_tokens }))
                agy_tokens_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.agy_tokens })); agy_tokens_sum = (Get-AgyUsageSum @($set | ForEach-Object { $_.agy_tokens }))
            }
        }
        return $bm
    }
    $byMode = & $buildByMode $items
    $claudeItems = @($items | Where-Object { -not $_.src_client })
    $agyItems = @($items | Where-Object { [bool]$_.src_client })
    $byClient = [ordered]@{
        claude = [ordered]@{ total = $claudeItems.Count; by_mode = (& $buildByMode $claudeItems) }
        agy    = [ordered]@{ total = $agyItems.Count; by_mode = (& $buildByMode $agyItems) }
    }
    $work = @($items | Where-Object { $_.mode -ne 'chat' })
    $summary = [ordered]@{
        total = $items.Count
        auto = @($items | Where-Object { $_.auto }).Count
        by_mode = $byMode
        by_client = $byClient
        tasks = [ordered]@{ ok = (Get-AgyUsageSum @($items | ForEach-Object { $_.task_ok })); fail = (Get-AgyUsageSum @($items | ForEach-Object { $_.task_fail })); cancel = (Get-AgyUsageSum @($items | ForEach-Object { $_.task_cancel })) }
        reason = [ordered]@{ with = @($work | Where-Object { $_.reason }).Count; total = $work.Count }
    }
    if ($subQuotasMap -and $subQuotasMap.Count -gt 0) {
        $summary["sub_quotas"] = $subQuotasMap
    }

    $byModel = New-Object System.Collections.ArrayList
    foreach ($g in @($items | Group-Object -Property @{ Expression = { "{0}`0{1}`0{2}" -f [string]$_.combo, [string]$_.mode, $(if ($_.src_client) { '1' } else { '0' }) } } | Sort-Object Count -Descending)) {
        $set = @($g.Group)
        $gRealMap = @{}
        foreach ($it in $set) {
            foreach ($rm in @($it.real_models)) {
                if ($null -eq $rm -or -not $rm.model) { continue }
                $mName = [string]$rm.model
                if (-not $gRealMap.ContainsKey($mName)) {
                    $gRealMap[$mName] = @{ model = $mName; short = [string]$rm.short; total = [int64]0 }
                }
                $gRealMap[$mName].total += [int64]$rm.total
            }
        }
        $gRealModels = @($gRealMap.Values | Sort-Object -Property @{ Expression = { $_.total }; Descending = $true }, @{ Expression = { $_.model }; Ascending = $true } | ForEach-Object {
            [pscustomobject][ordered]@{
                model = [string]$_.model
                short = [string]$_.short
                total = [int64]$_.total
            }
        })
        [void]$byModel.Add([ordered]@{
            combo = [string]$set[0].combo; mode = [string]$set[0].mode; count = $set.Count
            agy_caller = [bool]$set[0].src_client
            dur_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.dur_sec }))
            tokens_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.tokens }))
            agy_tokens_median = (Get-AgyUsageMedian @($set | ForEach-Object { $_.agy_tokens }))
            real_models = [object[]]$gRealModels
        })
    }

    $perDay = @{}
    foreach ($it in $items) {
        if (-not $perDay.ContainsKey($it.day)) {
            $perDay[$it.day] = @{
                direct = 0; delegate = 0; chat = 0
                claude = @{ direct = 0; delegate = 0; chat = 0 }
                agy    = @{ direct = 0; delegate = 0; chat = 0 }
            }
        }
        if ($perDay[$it.day].ContainsKey($it.mode)) { $perDay[$it.day][$it.mode]++ }
        $clientKey = if ($it.src_client) { "agy" } else { "claude" }
        if ($perDay[$it.day][$clientKey].ContainsKey($it.mode)) { $perDay[$it.day][$clientKey][$it.mode]++ }
    }
    $daily = New-Object System.Collections.ArrayList
    $today = $evalNow.ToLocalTime().Date
    for ($i = $Days - 1; $i -ge 0; $i--) {
        $key = $today.AddDays(-$i).ToString("yyyy-MM-dd")
        $d = if ($perDay.ContainsKey($key)) {
            $perDay[$key]
        } else {
            @{
                direct = 0; delegate = 0; chat = 0
                claude = @{ direct = 0; delegate = 0; chat = 0 }
                agy    = @{ direct = 0; delegate = 0; chat = 0 }
            }
        }
        [void]$daily.Add([ordered]@{
            date     = $key
            direct   = $d.direct
            delegate = $d.delegate
            chat     = $d.chat
            claude   = [ordered]@{ direct = $d.claude.direct; delegate = $d.claude.delegate; chat = $d.claude.chat }
            agy      = [ordered]@{ direct = $d.agy.direct; delegate = $d.agy.delegate; chat = $d.agy.chat }
        })
    }

    $limitsSummary = [ordered]@{}
    if ($null -ne $claudeInternal) {
        $clLat = $claudeInternal.Latest
        $clOut = [ordered]@{ basis = $claudeInternal.Basis }
        if ($clLat.Contains("five_hour")) { $clOut["five_hour"] = $clLat["five_hour"] }
        if ($clLat.Contains("seven_day")) { $clOut["weekly"] = $clLat["seven_day"] }
        if ($clLat.Contains("sessions")) { $clOut["sessions"] = $clLat["sessions"] }
        $limitsSummary["claude"] = $clOut
    }
    if ($null -ne $agyInternal) {
        $agLat = $agyInternal.Latest
        $agOut = [ordered]@{ basis = $agyInternal.Basis }
        if ($agLat.Contains("five_hour")) { $agOut["five_hour"] = $agLat["five_hour"] }
        if ($agLat.Contains("weekly")) { $agOut["weekly"] = $agLat["weekly"] }
        if ($agLat.Contains("sessions")) { $agOut["sessions"] = $agLat["sessions"] }
        $limitsSummary["agy"] = $agOut
    }

    $result = [ordered]@{
        updated_at = $updated
        collecting = $Collecting
        days = $Days
        client = $normClient
        summary = $summary
        limits = $limitsSummary
        by_model = [object[]]$byModel.ToArray()
        daily = [object[]]$daily.ToArray()
        rows = [object[]]@($items | Select-Object -First $RowLimit)
    }
    return (ConvertTo-Json -InputObject $result -Depth 10 -Compress)
}

if ($UsageCollect) {
    try {
        if (-not (Get-Command Open-AgyDb -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot "agy-db.ps1") }
        if (-not (Get-Command New-AgyUsageState -ErrorAction SilentlyContinue)) {
            $progPath = Join-Path $PSScriptRoot "agy-progress.ps1"
            if (Test-Path -LiteralPath $progPath) { . $progPath }
        }
        if (-not $UsageProjectsDir) { $UsageProjectsDir = if ($env:CLAUDE_PROJECTS_DIR) { $env:CLAUDE_PROJECTS_DIR } else { Join-Path $env:USERPROFILE ".claude\projects" } }
        if (-not $UsageAgyBrainDir) { $UsageAgyBrainDir = if ($env:AGY_USAGE_BRAIN_DIR) { $env:AGY_USAGE_BRAIN_DIR } else { Join-Path $env:USERPROFILE ".gemini\antigravity\brain" } }
        $collected = Invoke-AgyUsageCollect $UsageDbPath $UsageProjectsDir $UsageRuntimeDir $UsageRetentionDays $UsageAgyBrainDir
        Write-Output ("collected: files={0} questions={1} ran={2}" -f $collected.Files, $collected.Questions, $collected.Ran)
        exit 0
    } catch {
        [Console]::Error.WriteLine("usage-stats: " + $_.Exception.Message)
        exit 1
    }
}

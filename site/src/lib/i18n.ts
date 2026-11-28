export type Lang = "en" | "vi";

export interface Dict {
  docTitle: string;
  docDescription: string;
  skip: string;
  homeLabel: string;
  navLabel: string;
  navFeatures: string;
  navDemo: string;
  navWorkflow: string;
  navEngines: string;
  navInstall: string;
  navFaq: string;
  navCta: string;
  navMenuOpen: string;
  navMenuClose: string;
  githubLabel: string;
  langLabel: string;
  langShort: string;
  themeToDark: string;
  themeToLight: string;

  heroA: string;
  heroB: string;
  heroLede: string;
  ctaInstall: string;
  ctaGithub: string;
  metaFree: string;
  metaPlatforms: string;
  metaLicense: string;
  metaIdle: string;

  mockTabDeck: string;
  mockTabGraph: string;
  mockTabTelegram: string;
  mockCaption: string;

  demoTitle: string;
  demoLede: string;
  demoTabMain: string;
  demoTabGraph: string;
  demoTabHierarchy: string;
  demoTabWizard: string;
  demoTabPanes: string;
  demoCaptionMain: string;
  demoCaptionGraph: string;
  demoCaptionHierarchy: string;
  demoCaptionWizard: string;
  demoCaptionPanes: string;

  featuresTitle: string;
  featuresLede: string;
  f1: string; f1d: string;
  f2: string; f2d: string;
  f3: string; f3d: string;
  f4: string; f4d: string;
  f5: string; f5d: string;
  f6: string; f6d: string;
  f7: string; f7d: string;

  workflowTitle: string;
  workflowLede: string;
  w1t: string; w1d: string;
  w2t: string; w2d: string;
  w3t: string; w3d: string;
  w4t: string; w4d: string;

  enginesTitle: string;
  enginesLede: string;
  enginesScroll: string;
  colEngine: string;
  colTrust: string;
  colModels: string;
  colMcp: string;
  colBestFor: string;
  yes: string;
  no: string;
  eClaudeTrust: string; eClaudeModels: string; eClaudeMcp: string; eClaudeBest: string;
  eCodexTrust: string; eCodexModels: string; eCodexMcp: string; eCodexBest: string;
  eOpenCodeTrust: string; eOpenCodeModels: string; eOpenCodeMcp: string; eOpenCodeBest: string;
  enginesNote: string;

  securityTitle: string;
  securityLede: string;
  s1t: string; s1d: string;
  s2t: string; s2d: string;
  s3t: string; s3d: string;

  installTitle: string;
  installLede: string;
  installTabStart: string;
  installTabWorkers: string;
  installTabTelegram: string;
  installReq: string;
  copyLabel: string;
  copiedLabel: string;

  faqTitle: string;
  q1: string; a1: string;
  q2: string; a2: string;
  q3: string; a3: string;
  q4: string; a4: string;
  q5: string; a5: string;

  footer: string;
  license: string;
  fullGuide: string;
  cliRef: string;
  footerSite: string;
}

const en: Dict = {
  docTitle: "squad-devkit: one manager plans and checks, cheap workers do the typing",
  docDescription:
    "squad-devkit turns one terminal into an engineering team. One manager plans and verifies; isolated worker agents edit in parallel git worktrees. Idle agents cost nothing.",
  skip: "Skip to content",
  homeLabel: "squad-devkit home",
  navLabel: "Main navigation",
  navFeatures: "Features",
  navDemo: "Demo",
  navWorkflow: "How it works",
  navEngines: "Engines",
  navInstall: "Quick start",
  navFaq: "FAQ",
  navCta: "Quick start",
  navMenuOpen: "Open menu",
  navMenuClose: "Close menu",
  githubLabel: "View squad-devkit on GitHub",
  langLabel: "Chuyển sang Tiếng Việt",
  langShort: "VI",
  themeToDark: "Switch to dark theme",
  themeToLight: "Switch to light theme",

  heroA: "One manager plans and checks.",
  heroB: "Cheap workers do the typing.",
  heroLede:
    "squad-devkit turns one terminal into an engineering team. You talk to one manager agent — it splits the work, spawns isolated workers in parallel git worktrees, and verifies every diff before merge.",
  ctaInstall: "Quick start",
  ctaGithub: "View on GitHub",
  metaFree: "Free & open source",
  metaPlatforms: "macOS & Linux",
  metaLicense: "GPL-3.0",
  metaIdle: "Idle agents cost nothing",

  mockTabDeck: "Squad Deck",
  mockTabGraph: "Orchestration Graph",
  mockTabTelegram: "Telegram Remote",
  mockCaption: "Live preview of how squad-devkit coordinates workers without burning idle tokens.",

  demoTitle: "See your squad in action",
  demoLede: "Real tmux recordings from production runs — parallel worktrees, live deck, and hierarchy mode.",
  demoTabMain: "Parallel run",
  demoTabGraph: "Graph v2",
  demoTabHierarchy: "Hierarchy",
  demoTabWizard: "Setup wizard",
  demoTabPanes: "Classic panes",
  demoCaptionMain:
    "Three Claude Haiku workers fix a bug, write tests, and update docs in parallel, each in its own git worktree — then everything is merged and tests pass.",
  demoCaptionGraph: "Switch between the g graph and w swarm layout to watch every worker and message live.",
  demoCaptionHierarchy: "Scale larger initiatives with a top manager delegating to scoped sub-managers.",
  demoCaptionWizard: "Interactive setup wizard checks CLIs, configures engines, and verifies your workspace.",
  demoCaptionPanes: "Classic split-pane view showing manager and workers side by side in tmux.",

  featuresTitle: "Built for real repositories",
  featuresLede: "Every design choice keeps token burn low and your git history clean.",
  f1: "Fewer tokens, zero idle cost",
  f1d: "Workers start only when there is scoped work and exit as soon as they report back. Nothing polls in the background while idle.",
  f2: "Isolated git worktrees",
  f2d: "Every editing worker runs in its own git worktree and branch, with enforced file ownership so parallel edits never collide.",
  f3: "Live Squad Deck",
  f3d: "A clean observe-only dashboard docks inside Claude Code, showing each worker's state, model, tokens, and current step per tab.",
  f4: "Verified before merge",
  f4d: "The manager reads every diff, reruns your test suite, and catches stalls or time limits before anything lands in your repo.",
  f5: "Steer from your phone",
  f5d: "Connect a Telegram bot to check progress, answer worker questions, and approve commits from anywhere.",
  f6: "Your choice of engine",
  f6d: "Mix Claude, Codex, OpenCode, and Grok — match the cheapest capable model to each task's risk level.",
  f7: "Fast Rust message bus",
  f7d: "A tiny local Rust binary (`squad`) backed by SQLite coordinates briefs, reports, and Q&A with zero external daemons.",

  workflowTitle: "How a request moves",
  workflowLede: "Strict separation between planning, editing, and merging keeps every change auditable.",
  w1t: "1. Triage & Plan",
  w1d: "You give one request. The manager reads the codebase, writes a structured plan to `.squad/plans/`, and never edits project files directly.",
  w2t: "2. Parallel Worktrees",
  w2d: "`squad-worker` spawns each worker in its own git worktree with a scoped brief, owned paths, and time limit.",
  w3t: "3. Diff & Verification",
  w3d: "Workers report back through the SQLite bus. The manager inspects every diff and reruns checks; defects trigger a targeted fix run.",
  w4t: "4. Approved Merge",
  w4d: "Passing worktrees merge uncommitted into your workspace. A guard hook blocks `git commit` or `git push` until you explicitly approve.",

  enginesTitle: "Pick the right engine for each job",
  enginesLede: "Spend expensive reasoning where it matters; delegate mechanical work to fast, cheap workers.",
  enginesScroll: "Scrollable worker engine comparison table",
  colEngine: "Engine",
  colTrust: "Trust level",
  colModels: "Default / Models",
  colMcp: "MCP access",
  colBestFor: "Best used for",
  yes: "Yes",
  no: "No",
  eClaudeTrust: "Highest",
  eClaudeModels: "haiku default · sonnet / opus for complex work",
  eClaudeMcp: "Full in Manager · off in workers (lean tokens)",
  eClaudeBest: "Work that must be right the first time, tricky refactors, and high-risk changes.",
  eCodexTrust: "High",
  eCodexModels: "Codex CLI",
  eCodexMcp: "Scoped per worker via --mcp NAME",
  eCodexBest: "Everyday implementation, debugging, tests, and tasks needing MCP tools.",
  eOpenCodeTrust: "Medium (experimental)",
  eOpenCodeModels: "OpenCode / Grok",
  eOpenCodeMcp: "Via workspace CLI config",
  eOpenCodeBest: "Low-risk implementation or getting an independent second opinion.",
  enginesNote: "Built on top of the upstream `squad` SQLite message bus by mco-org.",

  securityTitle: "Guardrails by default",
  securityLede: "Autonomous workers are useful only when you trust the boundaries around them.",
  s1t: "Sandboxed workers",
  s1d: "Codex runs sandboxed to the project, and Claude runs shell commands strictly inside Claude Code's sandbox.",
  s2t: "Manager guard hooks",
  s2d: "A hook blocks the manager from editing project files outside `.squad/` and blocks `commit` or `push` without your approval.",
  s3t: "Zero stored credentials",
  s3d: "squad-devkit never stores API keys or tokens — it delegates directly to the CLIs already authenticated on your machine.",

  installTitle: "Up and running in three commands",
  installLede: "Works on macOS and Linux with bash, git, one manager CLI, and at least one worker engine.",
  installTabStart: "Quick start",
  installTabWorkers: "Direct workers",
  installTabTelegram: "Telegram remote",
  installReq: "Make sure `~/.local/bin` is on your PATH, then run `squad-devkit --doctor` to verify your setup.",
  copyLabel: "Copy commands",
  copiedLabel: "Copied",

  faqTitle: "Common questions",
  q1: "Why separate one manager from multiple workers?",
  a1: "Frontier models shine at architecture, planning, and code review, while smaller/cheaper models handle well-scoped edits quickly. Splitting the roles cuts token cost dramatically without sacrificing code quality.",
  q2: "Do idle workers keep consuming tokens or CPU?",
  a2: "No. Workers are spawned on demand for a specific brief and exit immediately after reporting back. When nothing is running, zero agents are alive and zero tokens are spent.",
  q3: "How does squad-devkit keep my git repository safe?",
  a3: "Every editing worker operates in an isolated git worktree on its own branch with explicit file ownership. The manager verifies the diff and reruns checks before merging uncommitted changes, and a guard hook prevents commits or pushes without your approval.",
  q4: "Which manager and worker CLIs are supported?",
  a4: "You can run Claude Code or Codex as the manager, and dispatch workers across `claude`, `codex`, `opencode`, and `grok`.",
  q5: "How does the Telegram bot work?",
  a5: "Run `squad-devkit telegram setup` once to pair your bot. From then on, you can monitor running squads, reply to questions, and steer any active manager directly from your phone.",

  footer: "Built by TungDaDev on top of squad by mco-org. Released under GPL-3.0.",
  license: "GPL-3.0 License",
  fullGuide: "Full guide",
  cliRef: "CLI reference",
  footerSite: "tungdadev.com",
};

const vi: Dict = {
  docTitle: "squad-devkit: một manager lên kế hoạch & kiểm tra, worker giá rẻ lo phần gõ code",
  docDescription:
    "squad-devkit biến một terminal thành cả đội ngũ kỹ sư AI. Một manager lập kế hoạch & kiểm duyệt; các worker chạy song song trên từng git worktree tách biệt. Không tốn token khi nhàn rỗi.",
  skip: "Bỏ qua đến nội dung chính",
  homeLabel: "Trang chủ squad-devkit",
  navLabel: "Điều hướng chính",
  navFeatures: "Tính năng",
  navDemo: "Demo",
  navWorkflow: "Cách hoạt động",
  navEngines: "Engines",
  navInstall: "Cài đặt",
  navFaq: "Hỏi đáp",
  navCta: "Cài đặt",
  navMenuOpen: "Mở menu",
  navMenuClose: "Đóng menu",
  githubLabel: "Xem squad-devkit trên GitHub",
  langLabel: "Switch to English",
  langShort: "EN",
  themeToDark: "Chuyển sang giao diện tối",
  themeToLight: "Chuyển sang giao diện sáng",

  heroA: "Một manager lên kế hoạch & kiểm tra.",
  heroB: "Worker giá rẻ lo phần gõ code.",
  heroLede:
    "squad-devkit biến một cửa sổ terminal thành một đội ngũ kỹ sư. Bạn chỉ cần trao đổi với một manager — nó tự chia việc, chạy song song các worker trên từng git worktree tách biệt và kiểm tra kỹ diff trước khi merge.",
  ctaInstall: "Bắt đầu nhanh",
  ctaGithub: "Xem trên GitHub",
  metaFree: "Miễn phí & mã nguồn mở",
  metaPlatforms: "macOS & Linux",
  metaLicense: "GPL-3.0",
  metaIdle: "Agent nhàn rỗi tốn 0 đồng",

  mockTabDeck: "Squad Deck",
  mockTabGraph: "Đồ thị điều phối",
  mockTabTelegram: "Điều khiển Telegram",
  mockCaption: "Mô phỏng cách squad-devkit điều phối worker song song mà không đốt token khi nhàn rỗi.",

  demoTitle: "Xem đội ngũ hoạt động thực tế",
  demoLede: "Bản ghi thật trên tmux — chạy song song nhiều worktree, Squad Deck trực tiếp và chế độ phân cấp.",
  demoTabMain: "Chạy song song",
  demoTabGraph: "Graph v2",
  demoTabHierarchy: "Phân cấp",
  demoTabWizard: "Setup wizard",
  demoTabPanes: "Split panes",
  demoCaptionMain:
    "Ba worker Claude Haiku cùng lúc sửa bug, viết test và cập nhật tài liệu trên 3 git worktree riêng, sau đó merge lại và chạy pass toàn bộ test.",
  demoCaptionGraph: "Chuyển nhanh giữa chế độ đồ thị `g` và swarm `w` để theo dõi từng worker trực tiếp.",
  demoCaptionHierarchy: "Mở rộng cho dự án lớn với manager chính điều phối nhiều sub-manager theo từng mảng.",
  demoCaptionWizard: "Trình cài đặt tương tác tự kiểm tra CLI, cấu hình engine và rà soát môi trường.",
  demoCaptionPanes: "Chế độ chia khung tmux truyền thống hiển thị manager và các worker cạnh nhau.",

  featuresTitle: "Thiết kế cho dự án thực chiến",
  featuresLede: "Mọi chi tiết đều tối ưu chi phí token và giữ lịch sử git sạch sẽ.",
  f1: "Tiết kiệm token, không tốn khi rảnh",
  f1d: "Worker chỉ khởi chạy khi có việc cụ thể và tự thoát ngay sau khi báo cáo xong. Không có tiến trình chạy ngầm hỏi thăm liên tục.",
  f2: "Git worktree tách biệt hoàn toàn",
  f2d: "Mỗi worker chỉnh sửa code chạy trên một git worktree và branch riêng, kèm kiểm soát quyền sở hữu file để không bao giờ đụng độ.",
  f3: "Squad Deck theo dõi trực tiếp",
  f3d: "Bảng điều khiển gắn ngay trong Claude Code, hiển thị trạng thái, model, lượng token và bước hiện tại của từng worker theo từng tab.",
  f4: "Kiểm duyệt kỹ trước khi merge",
  f4d: "Manager đọc toàn bộ diff, chạy lại bộ test và tự phát hiện treo hoặc quá thời gian trước khi bất kỳ thay đổi nào vào repo.",
  f5: "Điều khiển từ điện thoại",
  f5d: "Kết nối bot Telegram để theo dõi tiến độ, trả lời câu hỏi từ worker và duyệt commit ngay trên điện thoại.",
  f6: "Tự do chọn engine phù hợp",
  f6d: "Kết hợp linh hoạt Claude, Codex, OpenCode và Grok — chọn đúng model đủ dùng cho độ khó của từng tác vụ.",
  f7: "Message bus Rust + SQLite siêu gọn",
  f7d: "Binary Rust nhỏ gọn (`squad`) dùng SQLite điều phối giao việc, báo cáo và hỏi đáp ngay tại local, không cần daemon ngoài.",

  workflowTitle: "Một yêu cầu đi qua những bước nào",
  workflowLede: "Tách bạch hoàn toàn khâu lập kế hoạch, sửa code và merge giúp mọi thay đổi luôn minh bạch.",
  w1t: "1. Phân tích & Lập kế hoạch",
  w1d: "Bạn đưa ra yêu cầu. Manager đọc code, viết kế hoạch chi tiết vào `.squad/plans/` và tuyệt đối không tự ý sửa file dự án.",
  w2t: "2. Chạy song song trên Worktree",
  w2d: "`squad-worker` tạo git worktree riêng cho từng worker kèm brief rõ ràng, danh sách file được phép sửa và giới hạn thời gian.",
  w3t: "3. Đọc diff & Kiểm tra lại",
  w3d: "Worker gửi báo cáo qua SQLite bus. Manager đọc diff và chạy lại test; nếu có lỗi sẽ gửi lại đúng file:dòng để sửa tiếp.",
  w4t: "4. Merge khi bạn đồng ý",
  w4d: "Kết quả đạt chuẩn được merge (chưa commit) vào workspace. Hook bảo vệ chặn mọi lệnh `git commit` hoặc `git push` khi bạn chưa duyệt.",

  enginesTitle: "Chọn đúng engine cho từng việc",
  enginesLede: "Dành model mạnh cho phần kiến trúc & review; giao việc triển khai rõ ràng cho worker nhanh, rẻ.",
  enginesScroll: "Bảng so sánh các worker engine có thể cuộn ngang",
  colEngine: "Engine",
  colTrust: "Mức tin cậy",
  colModels: "Mặc định / Model",
  colMcp: "Hỗ trợ MCP",
  colBestFor: "Phù hợp nhất cho",
  yes: "Có",
  no: "Không",
  eClaudeTrust: "Cao nhất",
  eClaudeModels: "Mặc định haiku · sonnet / opus cho việc khó",
  eClaudeMcp: "Đầy đủ ở Manager · tắt ở worker (tiết kiệm token)",
  eClaudeBest: "Tác vụ cần chính xác ngay lần đầu, refactor phức tạp hoặc rủi ro cao.",
  eCodexTrust: "Cao",
  eCodexModels: "Codex CLI",
  eCodexMcp: "Bật chọn lọc theo worker (--mcp NAME)",
  eCodexBest: "Triển khai tính năng hằng ngày, debug, viết test và các việc cần MCP.",
  eOpenCodeTrust: "Trung bình (thử nghiệm)",
  eOpenCodeModels: "OpenCode / Grok",
  eOpenCodeMcp: "Theo cấu hình CLI của workspace",
  eOpenCodeBest: "Các tác vụ ít rủi ro hoặc cần góc nhìn kiểm chứng thứ hai.",
  enginesNote: "Xây dựng trên nền message bus SQLite `squad` của mco-org.",

  securityTitle: "An toàn mặc định ngay từ đầu",
  securityLede: "Agent tự động chỉ thực sự hữu ích khi ranh giới bảo vệ luôn chặt chẽ.",
  s1t: "Worker chạy trong sandbox",
  s1d: "Codex bị giới hạn trong dự án, còn Claude chỉ chạy lệnh shell trong sandbox riêng của Claude Code.",
  s2t: "Hook bảo vệ ở tầng Manager",
  s2d: "Guard hook chặn manager sửa file ngoài `.squad/` và chặn tuyệt đối `commit` / `push` nếu chưa có xác nhận từ bạn.",
  s3t: "Không lưu trữ thông tin đăng nhập",
  s3d: "squad-devkit không lưu API key hay token — toàn bộ sử dụng phiên đăng nhập có sẵn của các CLI trên máy bạn.",

  installTitle: "Chạy ngay chỉ với 3 dòng lệnh",
  installLede: "Hỗ trợ macOS và Linux với bash, git, một manager CLI và ít nhất một worker engine.",
  installTabStart: "Cài đặt nhanh",
  installTabWorkers: "Chạy worker trực tiếp",
  installTabTelegram: "Kết nối Telegram",
  installReq: "Đảm bảo `~/.local/bin` nằm trong PATH, sau đó chạy `squad-devkit --doctor` để kiểm tra môi trường.",
  copyLabel: "Sao chép lệnh",
  copiedLabel: "Đã chép",

  faqTitle: "Câu hỏi thường gặp",
  q1: "Tại sao lại tách riêng một manager và nhiều worker?",
  a1: "Model đầu bảng rất mạnh ở khâu phân tích, lập kế hoạch và review diff, trong khi các model nhỏ/rẻ xử lý rất nhanh các phần việc đã khoanh vùng rõ. Tách vai trò giúp giảm mạnh chi phí token mà chất lượng vẫn giữ nguyên.",
  q2: "Khi không có việc, worker có tốn token hay CPU không?",
  a2: "Không. Worker chỉ được khởi chạy theo yêu cầu cho một brief cụ thể và tự tắt ngay sau khi báo cáo xong. Khi nhàn rỗi sẽ không có agent nào chạy nền.",
  q3: "squad-devkit bảo vệ repo git của tôi như thế nào?",
  a3: "Mỗi worker sửa code trên một git worktree và branch tách biệt với quyền sở hữu file rõ ràng. Manager kiểm tra diff và chạy lại test trước khi merge (chưa commit), đồng thời guard hook chặn commit/push khi bạn chưa đồng ý.",
  q4: "Hỗ trợ những CLI manager và worker nào?",
  a4: "Bạn có thể dùng Claude Code hoặc Codex làm manager, và điều phối worker qua `claude`, `codex`, `opencode` và `grok`.",
  q5: "Bot Telegram hoạt động ra sao?",
  a5: "Chạy `squad-devkit telegram setup` một lần để ghép nối bot. Từ đó bạn có thể xem tiến độ, trả lời câu hỏi và điều phối các manager đang chạy ngay từ điện thoại.",

  footer: "Phát triển bởi TungDaDev trên nền squad của mco-org. Phát hành theo giấy phép GPL-3.0.",
  license: "Giấy phép GPL-3.0",
  fullGuide: "Tài liệu chi tiết",
  cliRef: "Tham chiếu CLI",
  footerSite: "tungdadev.com",
};

export const dictionaries: Record<Lang, Dict> = { en, vi };

export function fmt(template: string, vars: Record<string, string>): string {
  return template.replace(/\{(\w+)\}/g, (_, key: string) => vars[key] ?? "");
}

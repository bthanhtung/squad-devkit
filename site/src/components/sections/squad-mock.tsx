import { useState } from "react";
import { CheckCircle2, GitBranch, MessageSquare, Radio } from "lucide-react";
import { Container } from "@/components/layout";
import { useLang } from "@/lib/lang";
import { cn } from "@/lib/utils";

type View = "deck" | "graph" | "telegram";

const WORKERS = [
  {
    id: "dev-1",
    engine: "claude · haiku",
    branch: "squad/dev-1",
    status: "done",
    tokens: "18.4k tok",
    step: "Fixed null guard in auth/session.ts (+14 -3)",
  },
  {
    id: "dev-2",
    engine: "codex · sandbox",
    branch: "squad/dev-2",
    status: "running",
    tokens: "12.1k tok",
    step: "Writing unit tests for token refresh edge cases",
  },
  {
    id: "reviewer",
    engine: "claude · sonnet",
    branch: "read-only",
    status: "verified",
    tokens: "6.2k tok",
    step: "Diff clean · 0 regressions · awaiting merge",
  },
];

export function SquadMock() {
  const { t } = useLang();
  const [view, setView] = useState<View>("deck");

  const tabs: { id: View; label: string }[] = [
    { id: "deck", label: t.mockTabDeck },
    { id: "graph", label: t.mockTabGraph },
    { id: "telegram", label: t.mockTabTelegram },
  ];

  return (
    <Container>
      <div className="mx-auto max-w-[920px]">
        <div className="mb-4 flex justify-center">
          <div className="inline-flex flex-wrap items-center gap-1 rounded-full bg-muted p-1" role="tablist" aria-label="Preview mode">
            {tabs.map((tab) => (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={view === tab.id}
                onClick={() => setView(tab.id)}
                className={cn(
                  "inline-flex h-9 items-center rounded-full px-4 text-sm font-semibold transition-colors",
                  view === tab.id
                    ? "bg-card text-foreground shadow-sm"
                    : "text-muted-foreground hover:text-foreground",
                )}
              >
                {tab.label}
              </button>
            ))}
          </div>
        </div>

        <div className="term-window overflow-hidden rounded-3xl border shadow-big">
          {/* macOS titlebar */}
          <div className="term-bar flex items-center justify-between border-b px-4 py-3 text-xs text-slate-400">
            <div className="flex items-center gap-2">
              <span className="size-3 rounded-full bg-[#ff5f57]" />
              <span className="size-3 rounded-full bg-[#febc2e]" />
              <span className="size-3 rounded-full bg-[#28c840]" />
              <span className="ml-2 font-mono text-slate-300">tmux — squad-devkit (main)</span>
            </div>
            <span className="font-mono text-[11px] text-emerald-400">● 1 manager · 3 workers · 0 idle</span>
          </div>

          {/* Interactive view */}
          <div className="p-5 text-left font-mono text-[13px] sm:p-7">
            {view === "deck" ? (
              <div className="space-y-4">
                <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-800 pb-3 text-xs text-slate-400">
                  <span>
                    <strong className="text-sky-400">MANAGER</strong> claude-opus · plan{" "}
                    <span className="text-slate-300">.squad/plans/fix-session-refresh.md</span>
                  </span>
                  <span className="rounded-full bg-emerald-500/15 px-2.5 py-0.5 text-emerald-300">
                    guard hook: active
                  </span>
                </div>
                <div className="grid gap-3 md:grid-cols-3">
                  {WORKERS.map((w) => (
                    <div key={w.id} className="term-card flex flex-col gap-2 rounded-2xl border p-4">
                      <div className="flex items-center justify-between">
                        <span className="font-semibold text-white">{w.id}</span>
                        <span
                          className={cn(
                            "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px]",
                            w.status === "running"
                              ? "bg-sky-500/15 text-sky-300"
                              : "bg-emerald-500/15 text-emerald-300",
                          )}
                        >
                          {w.status === "running" ? (
                            <Radio className="size-3" aria-hidden="true" />
                          ) : (
                            <CheckCircle2 className="size-3" aria-hidden="true" />
                          )}
                          {w.status}
                        </span>
                      </div>
                      <div className="text-[11px] text-slate-400">{w.engine}</div>
                      <div className="flex items-center gap-1.5 text-[11px] text-indigo-300">
                        <GitBranch className="size-3 shrink-0" aria-hidden="true" />
                        <span>{w.branch}</span>
                      </div>
                      <p className="mt-1 text-xs leading-relaxed text-slate-300">{w.step}</p>
                      <div className="mt-auto pt-2 text-[11px] text-slate-500">{w.tokens}</div>
                    </div>
                  ))}
                </div>
              </div>
            ) : null}

            {view === "graph" ? (
              <div className="space-y-4 text-xs leading-relaxed text-slate-300">
                <div className="flex items-center justify-between text-slate-400">
                  <span>ORCHESTRATION GRAPH v2 · [g] graph · [w] swarm</span>
                  <span className="text-sky-400">.squad/messages.db</span>
                </div>
                <pre className="overflow-x-auto rounded-2xl border border-slate-800 bg-[#090c12] p-4 text-[12px] text-slate-200">
{`  You ──▶ manager (claude-opus) ──▶ .squad/plans/fix-session-refresh.md
               │
               ├──▶ dev-1    [claude/haiku]  worktree: squad/dev-1   ✓ merged
               ├──▶ dev-2    [codex]         worktree: squad/dev-2   ● testing
               └──▶ reviewer [claude/sonnet] read-only               ✓ 0 issues
               │
               ▼
          verify diff & rerun tests ──▶ ask approval ──▶ git commit`}
                </pre>
              </div>
            ) : null}

            {view === "telegram" ? (
              <div className="mx-auto max-w-lg space-y-3 font-sans text-sm">
                <div className="flex items-center gap-2 text-xs text-slate-400">
                  <MessageSquare className="size-4 text-sky-400" aria-hidden="true" />
                  <span>@squad_devkit_bot · connected to 1 active manager</span>
                </div>
                <div className="rounded-2xl rounded-tl-sm border border-slate-800 bg-[#141b29] p-3.5 text-slate-200">
                  <div className="mb-1 font-mono text-[11px] text-sky-400">manager · mikedadev.com</div>
                  All 3 workers finished. Diff verified and <code>npm test</code> passed (42/42). Ready to commit &amp; push?
                </div>
                <div className="ml-auto w-fit rounded-2xl rounded-tr-sm bg-[#1f6fe8] px-4 py-2.5 text-white">
                  Approve commit &amp; push
                </div>
                <div className="rounded-2xl rounded-tl-sm border border-slate-800 bg-[#141b29] p-3.5 text-emerald-300">
                  ✓ Committed <code>a8f31c2</code> and pushed to <code>main</code>. Workers exited (0 idle).
                </div>
              </div>
            ) : null}
          </div>
        </div>
        <p className="mt-4 text-center text-sm text-muted-foreground">{t.mockCaption}</p>
      </div>
    </Container>
  );
}

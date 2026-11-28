import { Check, Layers, Plug, Sparkles } from "lucide-react";
import { Section, SectionHeading } from "@/components/layout";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { UPSTREAM_URL } from "@/lib/links";
import type { Dict } from "@/lib/i18n";
import { useLang } from "@/lib/lang";
import { cn } from "@/lib/utils";

type EngineRow = {
  name: string;
  trust: keyof Dict;
  models: keyof Dict;
  mcpKey: keyof Dict;
  best: keyof Dict;
  highlight?: boolean;
};

const ENGINES: EngineRow[] = [
  { name: "claude", trust: "eClaudeTrust", models: "eClaudeModels", mcpKey: "eClaudeMcp", best: "eClaudeBest", highlight: true },
  { name: "codex", trust: "eCodexTrust", models: "eCodexModels", mcpKey: "eCodexMcp", best: "eCodexBest" },
  { name: "opencode / grok", trust: "eOpenCodeTrust", models: "eOpenCodeModels", mcpKey: "eOpenCodeMcp", best: "eOpenCodeBest" },
];

export function Engines() {
  const { t, lang } = useLang();

  const sharedItems =
    lang === "vi"
      ? [
          {
            icon: Layers,
            title: "Chia sẻ Context giữa các tab terminal",
            body: "Mọi tab chạy `squad-devkit` trong cùng repo dùng chung `.squad/plans/*.md` và SQLite bus `.squad/messages.db` — đồng bộ kế hoạch & tiến độ, nhưng Squad Deck vẫn lọc riêng worker của từng tab để không bị rối.",
          },
          {
            icon: Sparkles,
            title: "Chia sẻ Skills & Role Prompts",
            body: "Toàn bộ skills (`.agents/skills`, `.claude/skills`) và role templates (`templates/devkit/*.md`) có sẵn trên máy đều được manager ở mọi tab sử dụng đồng nhất mà không cần cấu hình lại.",
          },
          {
            icon: Plug,
            title: "Chia sẻ MCP có kiểm soát token",
            body: "Manager dùng trực tiếp toàn bộ MCP đã cài trên máy; khi giao việc cho worker, mặc định tắt MCP thừa để tiết kiệm token và bật chọn lọc qua `--mcp NAME` (Codex) hoặc cấu hình workspace (OpenCode).",
          },
        ]
      : [
          {
            icon: Layers,
            title: "Shared Context across terminal tabs",
            body: "Every `squad-devkit` tab in the same repo shares `.squad/plans/*.md` and the `.squad/messages.db` SQLite bus — keeping plans and history synced while Squad Deck filters each tab to its own workers.",
          },
          {
            icon: Sparkles,
            title: "Shared Skills & Role Prompts",
            body: "Repo and user skills (`.agents/skills`, `.claude/skills`) plus role templates (`templates/devkit/*.md`) are automatically shared across every manager tab with zero duplicate setup.",
          },
          {
            icon: Plug,
            title: "Shared MCP with token-safe scoping",
            body: "Managers access all configured MCP servers directly; workers keep context lean by disabling unused MCPs by default and enabling only what's needed via `--mcp NAME` (Codex) or workspace config (OpenCode).",
          },
        ];

  return (
    <Section id="engines" aria-labelledby="engines-title">
      <SectionHeading id="engines-title" title={t.enginesTitle} lede={t.enginesLede} />

      {/* Shared Context, Skills & MCP across terminal tabs */}
      <ul className="reveal mb-8 grid gap-4 md:grid-cols-3">
        {sharedItems.map(({ icon: Icon, title, body }) => (
          <li key={title} className="flex flex-col gap-2.5 rounded-3xl border border-border bg-accent-soft/50 p-6 shadow-soft">
            <div className="flex items-center gap-2.5">
              <span className="grid size-9 shrink-0 place-items-center rounded-xl bg-brand">
                <Icon className="size-4.5" aria-hidden="true" />
              </span>
              <h3 className="text-base font-semibold leading-snug">{title}</h3>
            </div>
            <p className="text-[0.9rem] leading-relaxed text-muted-foreground">{body}</p>
          </li>
        ))}
      </ul>

      <div className="reveal overflow-hidden rounded-3xl border border-border bg-card shadow-soft">
        <Table
          className="min-w-[760px]"
          containerProps={{
            role: "region",
            "aria-label": t.enginesScroll,
            tabIndex: 0,
            className: "focus-visible:outline-offset-[-3px]",
          }}
        >
          <TableHeader>
            <TableRow className="bg-muted/60">
              <TableHead scope="col" className="sticky left-0 z-10 w-44 bg-muted">
                {t.colEngine}
              </TableHead>
              <TableHead scope="col">{t.colTrust}</TableHead>
              <TableHead scope="col">{t.colModels}</TableHead>
              <TableHead scope="col">{t.colMcp}</TableHead>
              <TableHead scope="col">{t.colBestFor}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {ENGINES.map((row) => (
              <TableRow key={row.name} className={cn(row.highlight && "bg-accent-soft/40")}>
                <TableHead
                  scope="row"
                  className={cn(
                    "sticky left-0 z-10 align-top font-mono text-sm font-semibold shadow-[1px_0_0_var(--border)]",
                    row.highlight ? "bg-accent-soft text-link" : "bg-card",
                  )}
                >
                  {row.name}
                </TableHead>
                <TableCell className="font-medium">{t[row.trust]}</TableCell>
                <TableCell className="text-muted-foreground">{t[row.models]}</TableCell>
                <TableCell>
                  <span className="inline-flex items-center gap-1.5 font-medium text-success">
                    <Check className="size-4 shrink-0" aria-hidden="true" />
                    <span>{t[row.mcpKey]}</span>
                  </span>
                </TableCell>
                <TableCell className="text-muted-foreground">{t[row.best]}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </div>
      <p className="reveal mt-5 text-center text-[0.9rem] text-muted-foreground">
        <a
          href={UPSTREAM_URL}
          target="_blank"
          rel="noopener noreferrer"
          className="underline decoration-border underline-offset-4 hover:text-link"
        >
          {t.enginesNote}
        </a>
      </p>
    </Section>
  );
}

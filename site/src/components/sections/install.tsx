import { useState } from "react";
import { Check, Copy } from "lucide-react";
import { Section, SectionHeading } from "@/components/layout";
import { Button } from "@/components/ui/button";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import type { Dict } from "@/lib/i18n";
import { useLang } from "@/lib/lang";

const SNIPPETS: { id: string; tab: keyof Dict; code: string }[] = [
  {
    id: "start",
    tab: "installTabStart",
    code: `git clone https://github.com/bthanhtung/squad-devkit.git
squad-devkit/scripts/install-devkit.sh
squad-devkit "your request"`,
  },
  {
    id: "workers",
    tab: "installTabWorkers",
    code: `squad-worker dev-1 --engine codex --role dev --brief-file brief.md
squad-worker --list           # running workers and unmerged worktrees
squad-worker --merge dev-1    # apply worktree changes (uncommitted)
squad-worker --stop dev-1     # or --stop all`,
  },
  {
    id: "telegram",
    tab: "installTabTelegram",
    code: `squad-devkit telegram setup   # pair your Telegram bot once
squad-devkit --doctor         # verify CLIs, PATH, and workspace`,
  },
];

function CodeBox({ code }: { code: string }) {
  const { t } = useLang();
  const [copied, setCopied] = useState(false);

  const onCopy = async () => {
    try {
      await navigator.clipboard.writeText(code);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1800);
    } catch {
      /* clipboard blocked */
    }
  };

  return (
    <div className="term-window relative overflow-hidden rounded-3xl border shadow-big">
      <div className="term-bar flex items-center justify-between border-b px-5 py-3">
        <div className="flex items-center gap-2">
          <span className="size-3 rounded-full bg-[#ff5f57]" />
          <span className="size-3 rounded-full bg-[#febc2e]" />
          <span className="size-3 rounded-full bg-[#28c840]" />
          <span className="ml-2 font-mono text-xs text-slate-400">bash</span>
        </div>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          onClick={onCopy}
          className="h-8 gap-1.5 rounded-full px-3 text-xs text-slate-300 hover:bg-slate-800 hover:text-white"
        >
          {copied ? <Check className="size-3.5 text-emerald-400" aria-hidden="true" /> : <Copy className="size-3.5" aria-hidden="true" />}
          {copied ? t.copiedLabel : t.copyLabel}
        </Button>
      </div>
      <pre className="overflow-x-auto p-6 font-mono text-sm leading-relaxed text-slate-100">{code}</pre>
    </div>
  );
}

export function Install() {
  const { t } = useLang();
  return (
    <Section id="install" aria-labelledby="install-title">
      <SectionHeading id="install-title" title={t.installTitle} lede={t.installLede} />
      <Tabs defaultValue="start" className="reveal mx-auto max-w-3xl items-center">
        <TabsList className="mb-4">
          {SNIPPETS.map((s) => (
            <TabsTrigger key={s.id} value={s.id}>
              {t[s.tab]}
            </TabsTrigger>
          ))}
        </TabsList>
        {SNIPPETS.map((s) => (
          <TabsContent key={s.id} value={s.id} className="w-full">
            <CodeBox code={s.code} />
          </TabsContent>
        ))}
      </Tabs>
      <p className="reveal mt-6 text-center text-sm text-muted-foreground">{t.installReq}</p>
    </Section>
  );
}

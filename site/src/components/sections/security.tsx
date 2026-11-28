import { KeyRound, Lock, ShieldAlert, type LucideIcon } from "lucide-react";
import { Section, SectionHeading } from "@/components/layout";
import type { Dict } from "@/lib/i18n";
import { useLang } from "@/lib/lang";
import { cn } from "@/lib/utils";

const ITEMS: { icon: LucideIcon; title: keyof Dict; body: keyof Dict }[] = [
  { icon: Lock, title: "s1t", body: "s1d" },
  { icon: ShieldAlert, title: "s2t", body: "s2d" },
  { icon: KeyRound, title: "s3t", body: "s3d" },
];

export function Security() {
  const { t } = useLang();
  return (
    <Section aria-labelledby="security-title">
      <SectionHeading id="security-title" title={t.securityTitle} lede={t.securityLede} />
      <ul className="grid gap-4 md:grid-cols-3 lg:gap-5">
        {ITEMS.map(({ icon: Icon, title, body }, index) => (
          <li
            key={title}
            className={cn(
              "reveal flex flex-col gap-3 rounded-3xl border border-border bg-card p-7 shadow-soft sm:p-8",
              index === 1 && "d1",
              index === 2 && "d2",
            )}
          >
            <span className="grid size-11 place-items-center rounded-2xl bg-accent-soft text-link">
              <Icon className="size-5" aria-hidden="true" />
            </span>
            <h3 className="text-lg font-semibold leading-snug">{t[title]}</h3>
            <p className="text-[0.95rem] text-muted-foreground">{t[body]}</p>
          </li>
        ))}
      </ul>
    </Section>
  );
}

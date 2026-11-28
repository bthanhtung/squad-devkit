import { Section, SectionHeading } from "@/components/layout";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import type { Dict } from "@/lib/i18n";
import { useLang } from "@/lib/lang";
import { useTheme } from "@/lib/theme";
import { cn } from "@/lib/utils";

const STEPS: { title: keyof Dict; body: keyof Dict }[] = [
  { title: "w1t", body: "w1d" },
  { title: "w2t", body: "w2d" },
  { title: "w3t", body: "w3d" },
  { title: "w4t", body: "w4d" },
];

export function Workflow() {
  const { t, lang } = useLang();
  const { theme } = useTheme();
  const suffix = theme === "dark" ? "dark" : "light";

  return (
    <Section id="workflow" aria-labelledby="workflow-title">
      <SectionHeading id="workflow-title" title={t.workflowTitle} lede={t.workflowLede} />

      <Tabs defaultValue="arch" className="reveal mx-auto mb-10 max-w-[960px] items-center">
        <TabsList className="mb-4 justify-center">
          <TabsTrigger value="arch">{lang === "vi" ? "Kiến trúc hệ thống" : "System Architecture"}</TabsTrigger>
          <TabsTrigger value="flow">{lang === "vi" ? "Luồng xử lý yêu cầu" : "Request Lifecycle"}</TabsTrigger>
        </TabsList>
        <TabsContent value="arch" className="w-full">
          <div className="overflow-hidden rounded-3xl border border-border bg-card p-2 shadow-big sm:p-3">
            <img
              src={`/assets/architecture-${suffix}.svg`}
              alt="squad-devkit system architecture diagram"
              loading="lazy"
              decoding="async"
              className="w-full rounded-2xl"
            />
          </div>
        </TabsContent>
        <TabsContent value="flow" className="w-full">
          <div className="overflow-hidden rounded-3xl border border-border bg-card p-2 shadow-big sm:p-3">
            <img
              src={`/assets/request-flow-${suffix}.svg`}
              alt="squad-devkit request lifecycle sequence diagram"
              loading="lazy"
              decoding="async"
              className="w-full rounded-2xl"
            />
          </div>
        </TabsContent>
      </Tabs>

      <ol className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4 lg:gap-5">
        {STEPS.map((step, index) => (
          <li
            key={step.title}
            className={cn(
              "reveal flex flex-col gap-3 rounded-3xl border border-border bg-card p-7 shadow-soft",
              index === 1 && "d1",
              index === 2 && "d2",
              index === 3 && "d3",
            )}
          >
            <h3 className="text-lg font-semibold leading-snug">{t[step.title]}</h3>
            <p className="text-[0.95rem] text-muted-foreground">{t[step.body]}</p>
          </li>
        ))}
      </ol>
    </Section>
  );
}

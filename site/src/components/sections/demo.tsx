import { Section, SectionHeading } from "@/components/layout";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import type { Dict } from "@/lib/i18n";
import { useLang } from "@/lib/lang";

const DEMOS: { id: string; tab: keyof Dict; src: string; caption: keyof Dict }[] = [
  { id: "main", tab: "demoTabMain", src: "/assets/squad-devkit-demo.gif", caption: "demoCaptionMain" },
  { id: "graph", tab: "demoTabGraph", src: "/assets/orchestration-graph.gif", caption: "demoCaptionGraph" },
  { id: "hierarchy", tab: "demoTabHierarchy", src: "/assets/hierarchy.gif", caption: "demoCaptionHierarchy" },
  { id: "wizard", tab: "demoTabWizard", src: "/assets/setup-wizard.gif", caption: "demoCaptionWizard" },
  { id: "panes", tab: "demoTabPanes", src: "/assets/panes.gif", caption: "demoCaptionPanes" },
];

export function Demo() {
  const { t } = useLang();
  return (
    <Section id="demo" aria-labelledby="demo-title">
      <SectionHeading id="demo-title" title={t.demoTitle} lede={t.demoLede} />
      <Tabs defaultValue="main" className="reveal mx-auto max-w-[900px] items-center">
        <TabsList className="mb-4 justify-center">
          {DEMOS.map((d) => (
            <TabsTrigger key={d.id} value={d.id}>
              {t[d.tab]}
            </TabsTrigger>
          ))}
        </TabsList>
        {DEMOS.map((d) => (
          <TabsContent key={d.id} value={d.id} className="w-full">
            <figure>
              <div className="rounded-3xl bg-muted p-2.5 shadow-big sm:p-4">
                <img
                  src={d.src}
                  alt={t[d.caption]}
                  width={880}
                  height={520}
                  loading="lazy"
                  decoding="async"
                  className="w-full rounded-2xl border border-border"
                />
              </div>
              <figcaption className="mt-5 text-center text-sm text-muted-foreground">{t[d.caption]}</figcaption>
            </figure>
          </TabsContent>
        ))}
      </Tabs>
    </Section>
  );
}

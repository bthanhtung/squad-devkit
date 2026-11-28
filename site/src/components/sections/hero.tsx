import { Terminal } from "lucide-react";
import { GithubIcon } from "@/components/icons";
import { Container } from "@/components/layout";
import { Button } from "@/components/ui/button";
import { SquadMock } from "@/components/sections/squad-mock";
import { REPO_URL } from "@/lib/links";
import { useLang } from "@/lib/lang";

export function Hero() {
  const { t } = useLang();

  return (
    <div className="hero-glow pb-12 pt-12 sm:pb-16 sm:pt-16">
      <Container className="text-center">
        <h1 className="rise mx-auto max-w-4xl text-[clamp(2.25rem,6.5vw,4.5rem)] font-bold leading-[1.06] tracking-[-0.035em]">
          <span className="block">{t.heroA}</span>
          <span className="text-gradient block pb-[0.08em]">{t.heroB}</span>
        </h1>
        <p className="rise d1 mx-auto mt-5 max-w-2xl text-base text-muted-foreground sm:text-lg">{t.heroLede}</p>
        <div className="rise d2 mt-7 flex flex-col items-center justify-center gap-3 sm:flex-row">
          <Button asChild size="lg" className="w-full sm:w-auto">
            <a href="#install">
              <Terminal className="size-5" aria-hidden="true" />
              {t.ctaInstall}
            </a>
          </Button>
          <Button asChild size="lg" variant="secondary" className="w-full sm:w-auto">
            <a href={REPO_URL} target="_blank" rel="noopener noreferrer">
              <GithubIcon className="size-5" />
              {t.ctaGithub}
            </a>
          </Button>
        </div>
        <ul className="rise d3 mt-6 flex flex-wrap items-center justify-center gap-x-2 gap-y-1 text-sm font-medium text-muted-foreground">
          {[t.metaFree, t.metaPlatforms, t.metaLicense, t.metaIdle].map((item, index) => (
            <li key={item} className="flex items-center gap-2">
              {index > 0 ? <span aria-hidden="true" className="size-1 rounded-full bg-border" /> : null}
              {item}
            </li>
          ))}
        </ul>
      </Container>
      <div className="rise d4 mt-10 sm:mt-12">
        <SquadMock />
      </div>
    </div>
  );
}

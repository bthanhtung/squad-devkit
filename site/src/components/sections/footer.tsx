import { Container } from "@/components/layout";
import { AUTHOR_URL, CLI_URL, GUIDE_URL, REPO_URL, SECURITY_URL } from "@/lib/links";
import { useLang } from "@/lib/lang";

export function Footer() {
  const { t } = useLang();
  const link = "rounded-md font-medium text-foreground underline decoration-border underline-offset-4 hover:text-link";
  const ext = { target: "_blank", rel: "noopener noreferrer" } as const;
  return (
    <footer className="border-t border-border py-12">
      <Container className="flex flex-col items-center gap-5 text-center text-sm text-muted-foreground">
        <p className="max-w-xl">{t.footer}</p>
        <ul className="flex flex-wrap justify-center gap-x-6 gap-y-2">
          <li>
            <a href={GUIDE_URL} {...ext} className={link}>
              {t.fullGuide}
            </a>
          </li>
          <li>
            <a href={CLI_URL} {...ext} className={link}>
              {t.cliRef}
            </a>
          </li>
          <li>
            <a href={SECURITY_URL} {...ext} className={link}>
              Security
            </a>
          </li>
          <li>
            <a href={`${REPO_URL}/blob/main/LICENSE`} {...ext} className={link}>
              {t.license}
            </a>
          </li>
          <li>
            <a href={REPO_URL} {...ext} className={link}>
              GitHub
            </a>
          </li>
          <li>
            <a href={AUTHOR_URL} {...ext} className={link}>
              {t.footerSite}
            </a>
          </li>
        </ul>
      </Container>
    </footer>
  );
}

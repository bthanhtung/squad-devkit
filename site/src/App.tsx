import { ChristmasOverlay } from "@/components/christmas-overlay";
import { Demo } from "@/components/sections/demo";
import { Engines } from "@/components/sections/engines";
import { Faq } from "@/components/sections/faq";
import { Features } from "@/components/sections/features";
import { Footer } from "@/components/sections/footer";
import { Hero } from "@/components/sections/hero";
import { Install } from "@/components/sections/install";
import { Nav } from "@/components/sections/nav";
import { Security } from "@/components/sections/security";
import { Workflow } from "@/components/sections/workflow";
import { useLang } from "@/lib/lang";
import { useReveal } from "@/lib/reveal";

export function App() {
  const { t } = useLang();
  useReveal();

  const skip = () => document.getElementById("main")?.focus();

  return (
    <>
      <button
        type="button"
        onClick={skip}
        className="sr-only rounded-full bg-foreground px-5 py-3 font-semibold text-background focus:not-sr-only focus:fixed focus:left-4 focus:top-4 focus:z-[100]"
      >
        {t.skip}
      </button>
      <Nav />
      <ChristmasOverlay />
      <main id="main" tabIndex={-1} className="focus:outline-none">
        <Hero />
        <Features />
        <Demo />
        <Workflow />
        <Engines />
        <Security />
        <Install />
        <Faq />
      </main>
      <Footer />
    </>
  );
}

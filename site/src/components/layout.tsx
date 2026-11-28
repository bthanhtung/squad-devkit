import type { ComponentProps } from "react";
import { cn } from "@/lib/utils";

export function Container({ className, ...props }: ComponentProps<"div">) {
  return <div className={cn("mx-auto w-full max-w-[1160px] px-5 sm:px-8", className)} {...props} />;
}

/** A page section with a tight, balanced vertical rhythm. `id` doubles as the anchor target. */
export function Section({ className, children, ...props }: ComponentProps<"section">) {
  return (
    <section className={cn("border-t border-border/50 py-12 sm:py-16", className)} {...props}>
      <Container>{children}</Container>
    </section>
  );
}

export function SectionHeading({
  id,
  title,
  lede,
  className,
}: {
  id?: string;
  title: string;
  lede?: string;
  className?: string;
}) {
  return (
    <div className={cn("reveal mx-auto mb-8 max-w-2xl text-center sm:mb-10", className)}>
      <h2 id={id} className="text-[clamp(1.75rem,4vw,2.75rem)] font-bold">
        {title}
      </h2>
      {lede ? <p className="mt-3 text-base text-muted-foreground sm:text-lg">{lede}</p> : null}
    </div>
  );
}

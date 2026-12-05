import { useEffect, useState } from "react";
import { useChristmas } from "@/lib/christmas";

interface Flake {
  left: string;
  glyph: string;
  size: string;
  duration: string;
  delay: string;
  drift: string;
  opacity: number;
}

// 32 deterministic GPU-composited snowflakes falling top-to-bottom across the full screen.
const FLAKES: Flake[] = Array.from({ length: 32 }, (_, i) => ({
  left: `${((i * 3.15 + (i % 4) * 0.7) % 99).toFixed(1)}%`,
  glyph: i % 4 === 0 ? "❄" : i % 3 === 0 ? "✦" : "·",
  size: i % 4 === 0 ? "0.9rem" : i % 3 === 0 ? "0.68rem" : "1.05rem",
  duration: `${8 + (i * 3) % 10}s`,
  delay: `${-((i * 1.3) % 15).toFixed(1)}s`,
  drift: `${(i % 2 === 0 ? 1 : -1) * (16 + (i * 7) % 28)}px`,
  opacity: i % 4 === 0 ? 0.65 : 0.45,
}));

function MiniTree({ className }: { className?: string }) {
  return (
    <svg
      viewBox="0 0 48 64"
      width={36}
      height={48}
      fill="none"
      aria-hidden="true"
      className={className}
    >
      <polygon points="24,4 25.8,9 31,9 26.8,12 28.4,17 24,14 19.6,17 21.2,12 17,9 22.2,9" fill="#facc15" className="xmas-twinkle" />
      <polygon points="24,13 11,31 37,31" fill="#15803d" opacity="0.92" />
      <polygon points="24,23 8,43 40,43" fill="#166534" opacity="0.95" />
      <polygon points="24,33 5,54 43,54" fill="#14532d" />
      <rect x="20.5" y="54" width="7" height="8" rx="1.5" fill="#78350f" />
      <circle cx="20" cy="27" r="2" fill="#ef4444" className="xmas-twinkle" />
      <circle cx="28" cy="36" r="2" fill="#facc15" className="xmas-twinkle xmas-twinkle-b" />
      <circle cx="17" cy="45" r="2" fill="#38bdf8" className="xmas-twinkle xmas-twinkle-c" />
      <circle cx="31" cy="48" r="2" fill="#ef4444" className="xmas-twinkle" />
    </svg>
  );
}

export function ChristmasOverlay() {
  const { active } = useChristmas();
  const [paused, setPaused] = useState(false);

  useEffect(() => {
    if (!active) return;
    const onVis = () => setPaused(document.hidden);
    onVis();
    document.addEventListener("visibilitychange", onVis);
    return () => document.removeEventListener("visibilitychange", onVis);
  }, [active]);

  if (!active) return null;

  return (
    <div
      aria-hidden="true"
      data-xmas-paused={paused ? "1" : undefined}
      className="xmas-layer pointer-events-none fixed inset-0 z-40 overflow-hidden select-none"
    >
      {FLAKES.map((flake, idx) => (
        <span
          key={idx}
          className="xmas-flake"
          style={{
            left: flake.left,
            fontSize: flake.size,
            opacity: flake.opacity,
            animationDuration: flake.duration,
            animationDelay: flake.delay,
            ["--xmas-drift" as string]: flake.drift,
          }}
        >
          {flake.glyph}
        </span>
      ))}

      <div className="xmas-sleigh" title="">
        <span className="inline-flex items-center gap-0.5 text-base opacity-85 sm:text-lg">
          🦌🦌🛷🎅
        </span>
      </div>

      <MiniTree className="fixed bottom-3 left-3 hidden opacity-80 sm:block" />
      <MiniTree className="fixed bottom-3 right-3 hidden opacity-80 sm:block" />
    </div>
  );
}

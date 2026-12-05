import { useCallback, useEffect, useState } from "react";

const STORAGE_KEY = "squad-xmas";
const EVENT_NAME = "squad-xmas-change";

export function isDecember(date: Date = new Date()): boolean {
  return date.getMonth() === 11;
}

function queryOverride(): "on" | "off" | null {
  if (typeof window === "undefined") return null;
  const param = new URLSearchParams(window.location.search).get("xmas");
  if (param === "1" || param === "on" || param === "true") return "on";
  if (param === "0" || param === "off" || param === "false") return "off";
  return null;
}

function readState(): { available: boolean; active: boolean } {
  if (typeof window === "undefined") return { available: false, active: false };
  const forced = queryOverride();
  if (forced === "on") return { available: true, active: true };
  if (forced === "off") return { available: false, active: false };
  const dec = isDecember();
  if (!dec) return { available: false, active: false };
  try {
    const saved = localStorage.getItem(STORAGE_KEY);
    return { available: true, active: saved !== "off" };
  } catch {
    return { available: true, active: true };
  }
}

/**
 * Seasonal Christmas mode: automatically active during December (and automatically off
 * from January onward), with optional ?xmas=1/0 override and a persistent toggle.
 */
export function useChristmas() {
  // SSR-safe initial state; synced right after mount so prerendered HTML stays deterministic.
  const [state, setState] = useState<{ available: boolean; active: boolean }>({
    available: false,
    active: false,
  });

  useEffect(() => {
    const sync = () => setState(readState());
    sync();
    window.addEventListener(EVENT_NAME, sync);
    return () => window.removeEventListener(EVENT_NAME, sync);
  }, []);

  const toggle = useCallback(() => {
    setState((prev) => {
      const next = !prev.active;
      try {
        localStorage.setItem(STORAGE_KEY, next ? "on" : "off");
      } catch {
        /* remembered for this visit only */
      }
      window.dispatchEvent(new Event(EVENT_NAME));
      return { ...prev, active: next };
    });
  }, []);

  return { ...state, toggle };
}

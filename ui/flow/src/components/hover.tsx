import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type FocusEvent, type MouseEvent, type ReactNode } from 'react';

interface HoverApi {
  activeId: string | null;
  anchor: HTMLElement | null;
  show: (id: string, el: HTMLElement) => void;
  hide: (id: string) => void;
  close: () => void;
  keep: () => void;
}

const HoverCtx = createContext<HoverApi | null>(null);

export function HoverProvider({ children, initial }: { children: ReactNode; initial?: string }) {
  const [active, setActive] = useState<{ id: string; el: HTMLElement } | null>(null);
  const hideTimer = useRef<ReturnType<typeof setTimeout> | null>(null);

  const cancel = () => {
    if (hideTimer.current) clearTimeout(hideTimer.current);
    hideTimer.current = null;
  };
  const show = useCallback((id: string, el: HTMLElement) => {
    cancel();
    setActive({ id, el });
  }, []);
  const hide = useCallback((id: string) => {
    cancel();
    hideTimer.current = setTimeout(() => setActive((a) => (a?.id === id ? null : a)), 140);
  }, []);
  const close = useCallback(() => {
    cancel();
    setActive(null);
  }, []);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') close();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [close]);

  // ?hover=<id> opens a card on load (used for screenshots and links).
  useEffect(() => {
    if (!initial) return;
    let tries = 0;
    const timer = setInterval(() => {
      const el = document.querySelector<HTMLElement>(`[data-hover-id="${CSS.escape(initial)}"]`);
      if (el || ++tries > 40) {
        clearInterval(timer);
        if (el) setActive({ id: initial, el });
      }
    }, 100);
    return () => clearInterval(timer);
  }, [initial]);

  const api = useMemo<HoverApi>(
    () => ({ activeId: active?.id ?? null, anchor: active?.el ?? null, show, hide, close, keep: cancel }),
    [active, show, hide, close],
  );
  return <HoverCtx.Provider value={api}>{children}</HoverCtx.Provider>;
}

export function useHoverApi(): HoverApi {
  const c = useContext(HoverCtx);
  if (!c) throw new Error('useHoverApi outside HoverProvider');
  return c;
}

/** Props that make an element open the hover card for `id` on hover and on keyboard focus. */
export function useHover(id: string) {
  const api = useHoverApi();
  const active = api.activeId === id;
  return {
    'data-hover-id': id,
    'data-hover-active': active ? 'true' : undefined,
    'aria-describedby': active ? 'hover-card' : undefined,
    tabIndex: 0,
    onMouseEnter: (e: MouseEvent<HTMLElement>) => api.show(id, e.currentTarget),
    onMouseLeave: () => api.hide(id),
    onFocus: (e: FocusEvent<HTMLElement>) => api.show(id, e.currentTarget),
    onBlur: () => api.hide(id),
  };
}

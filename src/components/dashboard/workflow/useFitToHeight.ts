import { useLayoutEffect, useRef, useState } from "react";

// Below this the labels get too small to read; past it the page scrolls instead.
const MIN_SCALE = 0.6;
// Extra room under the canvas beyond the page's own bottom padding (which is
// already excluded from the available height) — none, so the last band sits
// exactly where the page padding begins.
const BOTTOM_GAP = 0;

function scrollParentOf(el: HTMLElement): HTMLElement | null {
  let node = el.parentElement;
  while (node) {
    const { overflowY } = getComputedStyle(node);
    if (overflowY === "auto" || overflowY === "scroll") return node;
    node = node.parentElement;
  }
  return null;
}

/**
 * Makes a block exactly fill the height left in its scroll container, so the
 * workflow map shows in full on any screen with no scrollbar and no empty
 * strip underneath:
 *  - too tall  -> scale the whole block down;
 *  - too short -> spread the spare height across the `gapCount` gaps between
 *    bands (returned as `extraGap`), rather than scaling up, which would
 *    blow the icons up on tall monitors.
 *
 * Uses a transform rather than shrinking fonts/spacing so the whole map
 * stays proportionate. The transform doesn't change layout size, so:
 *  - the outer box is given the scaled height explicitly (otherwise the
 *    untransformed height would still cause a scrollbar), and
 *  - the inner box is widened by 1/scale so after scaling it still spans
 *    the full width.
 * Connector lines need no change: they are measured with
 * getBoundingClientRect, which already reports the scaled geometry.
 */
export function useFitToHeight(enabled: boolean, gapCount: number) {
  const outerRef = useRef<HTMLDivElement>(null);
  const innerRef = useRef<HTMLDivElement>(null);
  const [scale, setScale] = useState(1);
  const [naturalHeight, setNaturalHeight] = useState<number | null>(null);
  const [extraGap, setExtraGap] = useState(0);
  // Read inside measure() without re-subscribing the observers.
  const extraGapRef = useRef(0);

  useLayoutEffect(() => {
    if (!enabled) {
      setScale(1);
      setNaturalHeight(null);
      setExtraGap(0);
      extraGapRef.current = 0;
      return;
    }
    const outer = outerRef.current;
    const inner = innerRef.current;
    if (!outer || !inner) return;
    const scroller = scrollParentOf(outer);

    let raf: number | null = null;
    const measure = () => {
      raf = null;
      // offsetHeight is the layout height, unaffected by the transform. Take
      // out the spare height we added ourselves to get the content's own
      // height.
      const natural = inner.offsetHeight - extraGapRef.current * gapCount;
      if (natural <= 0) return;
      const viewportBottom = scroller
        ? scroller.getBoundingClientRect().top + scroller.clientHeight - parseFloat(getComputedStyle(scroller).paddingBottom || "0")
        : window.innerHeight;
      const available = viewportBottom - outer.getBoundingClientRect().top - BOTTOM_GAP + (scroller?.scrollTop ?? 0);
      const next = Math.max(MIN_SCALE, Math.min(1, available / natural));
      const spare = next === 1 && gapCount > 0 ? Math.max(0, Math.floor((available - natural) / gapCount)) : 0;
      if (Math.abs(spare - extraGapRef.current) >= 1) {
        extraGapRef.current = spare;
        setExtraGap(spare);
      }
      setNaturalHeight((prev) => (prev !== null && Math.abs(prev - natural) < 1 ? prev : natural));
      // Widening the inner box changes how labels wrap, which changes the
      // natural height, which changes the scale — ignore sub-pixel churn so
      // that loop settles instead of oscillating.
      setScale((prev) => (Math.abs(prev - next) < 0.005 ? prev : next));
    };
    const schedule = () => {
      if (raf === null) raf = requestAnimationFrame(measure);
    };

    const ro = new ResizeObserver(schedule);
    ro.observe(inner);
    if (scroller) ro.observe(scroller);
    window.addEventListener("resize", schedule);
    schedule();
    return () => {
      ro.disconnect();
      window.removeEventListener("resize", schedule);
      if (raf !== null) cancelAnimationFrame(raf);
    };
  }, [enabled, gapCount]);

  const scaled = enabled && scale < 1;
  return {
    extraGap: enabled ? extraGap : 0,
    outerRef,
    innerRef,
    outerStyle: scaled && naturalHeight ? { height: naturalHeight * scale } : undefined,
    innerStyle: scaled
      ? { transform: `scale(${scale})`, transformOrigin: "top left", width: `${100 / scale}%` }
      : undefined,
  };
}

import { useCallback, useLayoutEffect, useRef, useState } from "react";
import type { WorkflowEdge } from "@/config/workflow";

// Connectors are measured from live DOM node positions (getBoundingClientRect)
// rather than computed from hardcoded pixel coordinates. Tile sizes shift
// with font-size, zoom level, and label length (i18n), and the number of
// tiles per band can change independent of layout code — a static coordinate
// table would silently go stale the first time any of that happened. This
// hook re-measures whenever the container or a tracked node resizes, so the
// lines always match what's actually on screen.

interface ConnectorPath {
  key: string;
  d: string;
}

interface Point {
  x: number;
  y: number;
}

const CORNER_RADIUS = 8;

/** Registry key for a node's whole tile (chip + label), used as the exit
 *  point for cross-band lines so they leave from under the label. */
export function tileKey(id: string): string {
  return `${id}::tile`;
}
// How far a same-row arc rises above the chips. Kept under the band's top
// padding (pt-4 = 16px) so the arc stays inside its own band.
const ARC_RISE = 12;

function anchorPoint(rect: DOMRect, containerRect: DOMRect, side: WorkflowEdge["fromSide"] | WorkflowEdge["toSide"]): Point {
  switch (side) {
    case "right":
      return { x: rect.right - containerRect.left, y: rect.top + rect.height / 2 - containerRect.top };
    case "left":
      return { x: rect.left - containerRect.left, y: rect.top + rect.height / 2 - containerRect.top };
    case "bottom":
      return { x: rect.left + rect.width / 2 - containerRect.left, y: rect.bottom - containerRect.top };
    case "top":
      return { x: rect.left + rect.width / 2 - containerRect.left, y: rect.top - containerRect.top };
  }
}

/**
 * Rounding a Z-shaped elbow (out - across - in) with two quarter-circles only
 * looks right when there's enough room for both: the construction inherently
 * overshoots the target's perpendicular coordinate by the corner radius, then
 * curves back to it. With a full 8px radius that overshoot is invisible next
 * to a normal elbow's travel distance, but when two nodes land only a few
 * pixels apart on the axis perpendicular to travel (e.g. a band node and a
 * rail item on nearly the same row), the overshoot is a large fraction of the
 * whole gap and reads as a stray loop/S-curve. Below that threshold, corners
 * go sharp (radius 0) instead of shrinking proportionally — a half-sized
 * rounded corner still overshoots by half the gap, so there's no smooth
 * middle ground; it's either a full radius or none.
 */
function buildPath(from: Point, to: Point, fromSide: WorkflowEdge["fromSide"], toSide: WorkflowEdge["toSide"]): string {
  if (fromSide === "right" && toSide === "left") {
    const perpGap = Math.abs(from.y - to.y);
    if (perpGap <= 2) {
      return `M ${from.x} ${from.y} L ${to.x} ${to.y}`;
    }
    const midX = from.x + (to.x - from.x) / 2;
    const r = perpGap >= CORNER_RADIUS * 2 ? CORNER_RADIUS : 0;
    const dir1 = to.y > from.y ? 1 : -1;
    const dir2 = to.y > from.y ? -1 : 1;
    return [
      `M ${from.x} ${from.y}`,
      `H ${midX - r}`,
      `Q ${midX} ${from.y} ${midX} ${from.y + r * dir1}`,
      `V ${to.y - r * dir2}`,
      `Q ${midX} ${to.y} ${midX + r} ${to.y}`,
      `H ${to.x}`,
    ].join(" ");
  }

  if (fromSide === "bottom" && toSide === "top") {
    const perpGap = Math.abs(from.x - to.x);
    if (perpGap <= 2) {
      return `M ${from.x} ${from.y} L ${to.x} ${to.y}`;
    }
    const midY = from.y + (to.y - from.y) / 2;
    const r = perpGap >= CORNER_RADIUS * 2 ? CORNER_RADIUS : 0;
    const dir1 = to.x > from.x ? 1 : -1;
    const dir2 = to.x > from.x ? -1 : 1;
    return [
      `M ${from.x} ${from.y}`,
      `V ${midY - r}`,
      `Q ${from.x} ${midY} ${from.x + r * dir1} ${midY}`,
      `H ${to.x - r * dir2}`,
      `Q ${to.x} ${midY} ${to.x} ${midY + r}`,
      `V ${to.y}`,
    ].join(" ");
  }

  // Same-row branch between non-adjacent nodes: arc up above the row and
  // back down, so the line clears the nodes in between instead of running
  // behind them.
  if (fromSide === "top" && toSide === "top") {
    const y = Math.min(from.y, to.y) - ARC_RISE;
    const r = Math.min(CORNER_RADIUS, ARC_RISE);
    const dir = to.x > from.x ? 1 : -1;
    return [
      `M ${from.x} ${from.y}`,
      `V ${y + r}`,
      `Q ${from.x} ${y} ${from.x + r * dir} ${y}`,
      `H ${to.x - r * dir}`,
      `Q ${to.x} ${y} ${to.x} ${y + r}`,
      `V ${to.y}`,
    ].join(" ");
  }

  // Fallback for any other side combination — straight line, still correct,
  // just not elbowed.
  return `M ${from.x} ${from.y} L ${to.x} ${to.y}`;
}

/** Draws an orthogonal polyline with rounded corners, skipping zero-length
 *  segments so degenerate routes (e.g. a lane that coincides with the source
 *  x) don't produce stray loops. */
function roundedPolyline(raw: Point[], radius = CORNER_RADIUS): string {
  const pts = raw.filter((p, i) => i === 0 || Math.abs(p.x - raw[i - 1].x) > 0.5 || Math.abs(p.y - raw[i - 1].y) > 0.5);
  if (pts.length < 2) return "";
  let d = `M ${pts[0].x} ${pts[0].y}`;
  for (let i = 1; i < pts.length - 1; i++) {
    const prev = pts[i - 1];
    const cur = pts[i];
    const next = pts[i + 1];
    const lenIn = Math.hypot(cur.x - prev.x, cur.y - prev.y);
    const lenOut = Math.hypot(next.x - cur.x, next.y - cur.y);
    const r = Math.min(radius, lenIn / 2, lenOut / 2);
    const inX = (cur.x - prev.x) / lenIn;
    const inY = (cur.y - prev.y) / lenIn;
    const outX = (next.x - cur.x) / lenOut;
    const outY = (next.y - cur.y) / lenOut;
    d += ` L ${cur.x - inX * r} ${cur.y - inY * r} Q ${cur.x} ${cur.y} ${cur.x + outX * r} ${cur.y + outY * r}`;
  }
  const last = pts[pts.length - 1];
  return `${d} L ${last.x} ${last.y}`;
}

/**
 * Cross-band routing. A straight drop from one band to a band further down
 * would run behind every node and label in between, so the line instead:
 *   1. leaves from under the source tile's label (not the chip, whose label
 *      sits directly beneath it),
 *   2. runs along the empty gap below the source band,
 *   3. if bands are skipped, travels down the column gutter just left of the
 *      target column — gutters are free of nodes because every band shares
 *      the same grid,
 *   4. runs along the gap above the target band and drops into the chip's top.
 * Every edge into the same target shares that last lane, so several sources
 * merge into one clean bus instead of a fan of parallel lines.
 */
function routeAcrossBands(
  fromChip: HTMLElement,
  fromTile: HTMLElement,
  toChip: HTMLElement,
  containerRect: DOMRect,
): Point[] | null {
  const srcBand = fromChip.closest<HTMLElement>("[data-wf-band]");
  const tgtBand = toChip.closest<HTMLElement>("[data-wf-band]");
  const grid = toChip.closest<HTMLElement>("[data-wf-grid]");
  if (!srcBand || !tgtBand || !grid || srcBand === tgtBand) return null;

  const ox = containerRect.left;
  const oy = containerRect.top;
  const chipFrom = fromChip.getBoundingClientRect();
  const tileFrom = fromTile.getBoundingClientRect();
  const chipTo = toChip.getBoundingClientRect();
  const srcRect = srcBand.getBoundingClientRect();
  const tgtRect = tgtBand.getBoundingClientRect();

  const midGap = (above: DOMRect, below: Element | null, fallback: number) =>
    below ? (above.bottom + below.getBoundingClientRect().top) / 2 : above.bottom + fallback;
  const yBelowSrc = midGap(srcRect, srcBand.nextElementSibling, 14) - oy;
  const prev = tgtBand.previousElementSibling;
  const yAboveTgt = (prev ? (prev.getBoundingClientRect().bottom + tgtRect.top) / 2 : tgtRect.top - 14) - oy;

  const sx = chipFrom.left + chipFrom.width / 2 - ox;
  const sy = tileFrom.bottom - oy;
  const tx = chipTo.left + chipTo.width / 2 - ox;
  const ty = chipTo.top - oy;

  if (srcBand.nextElementSibling === tgtBand) {
    const y = yBelowSrc;
    return [{ x: sx, y: sy }, { x: sx, y }, { x: tx, y }, { x: tx, y: ty }];
  }

  // Gutter just left of the target column, measured from the live grid.
  const gridRect = grid.getBoundingClientRect();
  const style = getComputedStyle(grid);
  const cols = style.gridTemplateColumns.split(" ").filter(Boolean).length || 1;
  const colGap = parseFloat(style.columnGap) || 0;
  const pitch = (gridRect.width + colGap) / cols;
  const colIndex = Math.max(0, Math.min(cols - 1, Math.floor((tx + ox - gridRect.left) / pitch)));
  const gx = (colIndex === 0 ? gridRect.left - 10 : gridRect.left + colIndex * pitch - colGap / 2) - ox;

  return [
    { x: sx, y: sy },
    { x: sx, y: yBelowSrc },
    { x: gx, y: yBelowSrc },
    { x: gx, y: yAboveTgt },
    { x: tx, y: yAboveTgt },
    { x: tx, y: ty },
  ];
}

export function useConnectorGeometry(
  containerRef: React.RefObject<HTMLElement>,
  edges: WorkflowEdge[],
): { paths: ConnectorPath[]; viewBox: string; registerRef: (id: string, el: HTMLElement | null) => void } {
  const nodesRef = useRef(new Map<string, HTMLElement>());
  const [paths, setPaths] = useState<ConnectorPath[]>([]);
  const [viewBox, setViewBox] = useState("0 0 0 0");
  const rafRef = useRef<number | null>(null);
  const nodeObserverRef = useRef<ResizeObserver | null>(null);
  // Holds the latest scheduler so registerRef (stable, empty-deps callback
  // per node-tile identity) can always trigger a fresh recompute without
  // itself depending on `edges`/`containerRef`.
  const scheduleRecomputeRef = useRef<() => void>(() => {});

  const registerRef = useCallback((id: string, el: HTMLElement | null) => {
    const prev = nodesRef.current.get(id);
    if (prev && prev !== el) nodeObserverRef.current?.unobserve(prev);

    if (el) {
      nodesRef.current.set(id, el);
      nodeObserverRef.current?.observe(el);
    } else {
      nodesRef.current.delete(id);
    }
    scheduleRecomputeRef.current();
  }, []);

  const recompute = useCallback(() => {
    const container = containerRef.current;
    if (!container) return;

    const containerRect = container.getBoundingClientRect();
    setViewBox(`0 0 ${containerRect.width} ${containerRect.height}`);

    const next: ConnectorPath[] = [];
    for (const edge of edges) {
      const fromEl = nodesRef.current.get(edge.from);
      const toEl = nodesRef.current.get(edge.to);
      if (!fromEl || !toEl) continue; // node hidden by permission gating, etc.

      if (edge.fromSide === "bottom" && edge.toSide === "top") {
        const fromTile = nodesRef.current.get(tileKey(edge.from)) ?? fromEl;
        const route = routeAcrossBands(fromEl, fromTile, toEl, containerRect);
        if (route) {
          next.push({ key: `${edge.from}->${edge.to}`, d: roundedPolyline(route) });
          continue;
        }
      }

      const fromPoint = anchorPoint(fromEl.getBoundingClientRect(), containerRect, edge.fromSide);
      const toPoint = anchorPoint(toEl.getBoundingClientRect(), containerRect, edge.toSide);
      next.push({
        key: `${edge.from}->${edge.to}`,
        d: buildPath(fromPoint, toPoint, edge.fromSide, edge.toSide),
      });
    }
    // Ref callbacks re-fire on every render, which schedules a recompute;
    // only commit when the geometry actually changed, or setPaths would
    // re-render the canvas and loop.
    setPaths((prev) =>
      prev.length === next.length && prev.every((p, i) => p.key === next[i].key && p.d === next[i].d) ? prev : next,
    );
  }, [containerRef, edges]);

  const scheduleRecompute = useCallback(() => {
    if (rafRef.current !== null) cancelAnimationFrame(rafRef.current);
    rafRef.current = requestAnimationFrame(() => {
      rafRef.current = null;
      recompute();
    });
  }, [recompute]);

  useLayoutEffect(() => {
    scheduleRecomputeRef.current = scheduleRecompute;
  }, [scheduleRecompute]);

  useLayoutEffect(() => {
    const container = containerRef.current;
    if (!container) return;

    const ro = new ResizeObserver(() => scheduleRecomputeRef.current());
    nodeObserverRef.current = ro;
    ro.observe(container);
    for (const el of nodesRef.current.values()) ro.observe(el);

    scheduleRecompute();

    const onWindowResize = () => scheduleRecomputeRef.current();
    window.addEventListener("resize", onWindowResize);

    return () => {
      ro.disconnect();
      nodeObserverRef.current = null;
      window.removeEventListener("resize", onWindowResize);
      if (rafRef.current !== null) cancelAnimationFrame(rafRef.current);
    };
    // containerRef is a ref object (stable identity); scheduleRecompute is
    // intentionally omitted so the observer isn't torn down and recreated on
    // every edges-array identity change — the ref above already carries the
    // latest closure for both the ResizeObserver and window resize handler.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [containerRef]);

  // Re-measure whenever the edge list itself changes identity (e.g. gating
  // toggles which edges are relevant).
  useLayoutEffect(() => {
    scheduleRecompute();
  }, [scheduleRecompute]);

  return { paths, viewBox, registerRef };
}

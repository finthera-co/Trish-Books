import { useSubscriptionLimits } from "@/hooks/useSubscriptionLimits";
import WorkflowNodeTile from "./WorkflowNodeTile";
import { WORKFLOW_BANDS, type WorkflowBand } from "@/config/workflow";

// Every band shares one column grid sized to the longest band, so step N of
// each band sits in the same column and spacing is identical everywhere.
const GRID_COLUMNS = Math.max(
  ...WORKFLOW_BANDS.flatMap((b) => b.nodes.map((n) => n.col)),
);

interface Props {
  band: WorkflowBand;
  registerRef: (id: string, el: HTMLElement | null) => void;
}

export default function WorkflowBandRow({ band, registerRef }: Props) {
  const { isModuleAllowed, planName } = useSubscriptionLimits();

  return (
    <div className="relative" data-wf-band={band.id}>
      <div className="absolute left-6 top-0 z-20 -translate-y-1/2">
        <span
          className="rounded-full border bg-muted px-3 py-0.5 text-xs font-semibold"
          style={{
            color: `hsl(${band.accentVar})`,
            borderColor: `hsl(${band.accentVar} / 55%)`,
          }}
        >
          {band.label}
        </span>
      </div>
      <div className="rounded-lg border border-dashed border-border/70 bg-card/40 px-5 pb-2 pt-4">
        <div
          data-wf-grid
          className="flex flex-wrap items-start gap-x-10 gap-y-4 md:grid md:justify-items-center md:gap-x-4"
          style={{
            gridTemplateColumns: `repeat(${GRID_COLUMNS}, minmax(0, 1fr))`,
          }}
        >
          {[...band.nodes]
            .sort((a, b) => a.col - b.col)
            .map((node) => {
              const isSoon = node.path === null;
              const isLocked = !isSoon && !isModuleAllowed(node.moduleId);
              const disabled = isSoon || isLocked;
              return (
                <div
                  key={node.id}
                  className="contents md:flex md:w-full md:justify-center"
                  style={{ gridColumn: node.col }}
                >
                  <WorkflowNodeTile
                    node={node}
                    accentVar={band.accentVar}
                    disabled={disabled}
                    reason={isSoon ? "soon" : isLocked ? "locked" : undefined}
                    planName={planName}
                    registerRef={registerRef}
                  />
                </div>
              );
            })}
        </div>
      </div>
    </div>
  );
}

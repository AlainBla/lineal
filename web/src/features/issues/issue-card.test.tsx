import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import "@/app/test-polyfills";
import { TooltipProvider } from "@/components/ui/tooltip";

import type { IssueLookup } from "./issue-lookup";
import { IssueCardBody, IssueCardHover, IssueRow } from "./issue-row";
import { makeIssue, renderWithApp } from "./test-fixtures";

const lookup: IssueLookup = {
  state: () => undefined,
  label: () => undefined,
  projectName: () => null,
  project: () => null,
  milestoneName: () => null,
  assigneeName: () => null,
  cycleName: () => null,
  estimationType: () => "notUsed",
};

const issue = makeIssue({ id: "a", identifier: "ENG-1", stateEnteredAt: "2026-10-12T09:00:00Z" });

describe("Verweildauer im Status auf der Board-Karte", () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-10-17T10:00:00Z"));
  });
  afterEach(() => vi.useRealTimers());

  it("zeigt die Zeit seit dem letzten Statuswechsel in der Kopfzeile", () => {
    render(<IssueCardBody issue={issue} lookup={lookup} />);
    const body = screen.getByTestId("issue-card-body");
    expect(within(body).getByTestId("card-state-age")).toHaveTextContent("5d");
  });

  it("nennt im Hover das Eintrittsdatum", async () => {
    render(
      <TooltipProvider delayDuration={0}>
        <IssueCardHover issue={issue} lookup={lookup}>
          <div>Karte</div>
        </IssueCardHover>
      </TooltipProvider>,
    );
    await userEvent.hover(screen.getByText("Karte"));
    const hover = await screen.findByTestId("card-hover");
    expect(within(hover).getByText("In status since")).toBeInTheDocument();
    expect(within(hover).getByText("12 Oct (5d)")).toBeInTheDocument();
  });
});

describe("Project-Chip (LIN-5)", () => {
  const withProject: IssueLookup = {
    ...lookup,
    project: (id) =>
      id === "p1" ? { id: "p1", name: "Apollo Landing", color: "#ff0000", icon: null } : null,
  };

  it("zeigt den Projektnamen auf der Karte, wenn das Issue ein Projekt hat", () => {
    render(<IssueCardBody issue={{ ...issue, projectId: "p1" }} lookup={withProject} />);
    expect(screen.getByTestId("project-chip")).toHaveTextContent("Apollo Landing");
  });

  it("zeigt nichts ohne Projekt oder bei abgewählter Eigenschaft", () => {
    const { rerender } = render(<IssueCardBody issue={issue} lookup={withProject} />);
    expect(screen.queryByTestId("project-chip")).toBeNull();
    rerender(
      <IssueCardBody issue={{ ...issue, projectId: "p1" }} lookup={withProject} display={["id"]} />,
    );
    expect(screen.queryByTestId("project-chip")).toBeNull();
  });
});

describe("Termin-Pill (LIN-98)", () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-12-01T12:00:00Z"));
  });
  afterEach(() => vi.useRealTimers());

  it("zeigt auf der Karte einen überfälligen Termin rot mit Label", () => {
    render(<IssueCardBody issue={{ ...issue, dueDate: "2026-11-28" }} lookup={lookup} />);
    const pill = screen.getByTestId("due-pill");
    expect(pill).toHaveAttribute("data-due-status", "overdue");
    expect(pill).toHaveTextContent("3d overdue");
  });

  it("zeigt in der Listenzeile einen baldigen Termin", async () => {
    await renderWithApp(
      <IssueRow
        issue={{ ...issue, dueDate: "2026-12-02" }}
        ws="acme"
        lookup={lookup}
        focused={false}
        onFocus={() => {}}
      />,
    );
    const pill = await screen.findByTestId("due-pill");
    expect(pill).toHaveAttribute("data-due-status", "soon");
    expect(pill).toHaveTextContent("in 1d");
  });

  it("alarmiert nicht bei abgeschlossenem Issue mit vergangenem Termin", () => {
    render(
      <IssueCardBody
        issue={{ ...issue, dueDate: "2026-11-28", stateType: "completed" }}
        lookup={lookup}
      />,
    );
    const pill = screen.getByTestId("due-pill");
    expect(pill).toHaveAttribute("data-due-status", "settled");
    expect(pill).toHaveTextContent("28 Nov");
    expect(pill).not.toHaveTextContent("overdue");
  });

  it("zeigt kein Pill ohne Termin oder bei abgewählter Eigenschaft", () => {
    const { rerender } = render(<IssueCardBody issue={issue} lookup={lookup} />);
    expect(screen.queryByTestId("due-pill")).toBeNull();
    rerender(
      <IssueCardBody
        issue={{ ...issue, dueDate: "2026-11-28" }}
        lookup={lookup}
        display={["id"]}
      />,
    );
    expect(screen.queryByTestId("due-pill")).toBeNull();
  });
});

describe("Blocked-Indikator (LIN-79)", () => {
  const blocked = makeIssue({
    id: "b",
    identifier: "ENG-2",
    blockedByIdentifiers: ["ENG-123"],
  });

  it("zeigt auf der Board-Karte ein Blocked-Icon mit barrierefreiem Label", () => {
    render(<IssueCardBody issue={blocked} lookup={lookup} />);
    expect(screen.getByLabelText("Blocked by ENG-123")).toBeInTheDocument();
  });

  it("zeigt kein Blocked-Icon ohne offene Blocker", () => {
    render(<IssueCardBody issue={issue} lookup={lookup} />);
    expect(screen.queryByTestId("blocked-icon")).toBeNull();
  });

  it("zeigt in der Listenzeile ein Blocked-Icon mit den blockierenden Kennungen", async () => {
    await renderWithApp(
      <IssueRow issue={blocked} ws="acme" lookup={lookup} focused={false} onFocus={() => {}} />,
    );
    expect(await screen.findByLabelText("Blocked by ENG-123")).toBeInTheDocument();
  });
});

//
//  WorkflowFlowTests.swift
//  CastSnipTests
//
//  The start screen's Edit → Finish flow: which lane each host track fills, the stage copy,
//  and when the iPad funnel collapses to a strip.
//

import Foundation
import Testing
@testable import CastSnip

struct WorkflowFlowTests {
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/x/\(name)") }

    @Test func emptyLanesAreIncomplete() {
        let lanes = HostLanes.empty
        #expect(lanes.a == nil)
        #expect(lanes.b == nil)
        #expect(!lanes.isComplete)
        #expect(lanes.filledCount == 0)
        #expect(lanes.nextEmptyLane == .a)
    }

    @Test func pendingTrackFillsLaneA() {
        let lanes = HostLanes(pending: url("jon.mp3"))
        #expect(lanes.a == url("jon.mp3"))
        #expect(lanes.b == nil)
        #expect(lanes.filledCount == 1)
        #expect(lanes.nextEmptyLane == .b)
    }

    @Test func nilPendingIsEmpty() {
        #expect(HostLanes(pending: nil) == .empty)
    }

    @Test func selectionIsOrderedByNameWithAFirst() {
        let lanes = HostLanes(selection: [url("mostly_eric.mp3"), url("jon.mp3")])
        #expect(lanes.a == url("jon.mp3"))
        #expect(lanes.b == url("mostly_eric.mp3"))
        #expect(lanes.isComplete)
        #expect(lanes.nextEmptyLane == nil)
    }

    @Test func oneSelectedFillsAOnly() {
        let lanes = HostLanes(selection: [url("jon.mp3")])
        #expect(lanes.filledCount == 1)
        #expect(lanes.a == url("jon.mp3"))
        #expect(lanes.b == nil)
    }

    @Test func selectionBeyondTwoKeepsTheFirstTwoOrdered() {
        let lanes = HostLanes(selection: [url("c.mp3"), url("a.mp3"), url("b.mp3")])
        #expect(lanes.a == url("a.mp3"))
        #expect(lanes.b == url("b.mp3"))
    }

    @Test func startScreenDropRulesStillOrderByName() {
        #expect(Workspace.ordered([url("b.mp3"), url("a.mp3")]).map(\.lastPathComponent) == ["a.mp3", "b.mp3"])
        #expect(HostLanes(selection: [url("b.mp3"), url("a.mp3")]).a?.lastPathComponent == "a.mp3")
    }

    @Test func finishNeverPromisesMasteringOrUpload() {
        var all = [WorkflowCopy.editLabel, WorkflowCopy.finishLabel, WorkflowCopy.editTitle, WorkflowCopy.editDetail,
                   WorkflowCopy.finishTitle, WorkflowCopy.finishDetail, WorkflowCopy.encodeChip,
                   WorkflowCopy.skipHeading, WorkflowCopy.skipDetail, WorkflowCopy.padFinishHint, WorkflowCopy.padSelectHint,
                   WorkflowCopy.chooseHeading, WorkflowCopy.chooseDetail, WorkflowCopy.continueHeading, WorkflowCopy.pendingHint("jon.mp3")]
        for row in WorkflowCopy.finishRows { all += [row.title, row.detail] }
        for text in all {
            for banned in ["master", "publish", "upload", "polish"] {
                #expect(!text.localizedCaseInsensitiveContains(banned), "\"\(text)\" mentions \(banned)")
            }
        }
    }

    @Test func stageLabelsAreExact() {
        #expect(WorkflowCopy.editLabel == "Step 1 · Edit")
        #expect(WorkflowCopy.finishLabel == "Step 2 · Finish")
    }

    @Test func finishRowsGroupTitleAndSummaryThenChaptersAndArt() {
        #expect(WorkflowCopy.finishRows.map(\.title) == ["Episode title & summary", "Chapters & chapter art"])
    }

    @Test func pendingHintNamesTheDroppedFileAndAsksForTheOtherHost() {
        let hint = WorkflowCopy.pendingHint("jon.mp3")
        #expect(hint.contains("jon.mp3"))
        #expect(hint.localizedCaseInsensitiveContains("other host"))
    }

    @Test func columnsShareTheWindowWithinLimits() {
        // two columns + the gap + padding on both sides
        let chrome = FlowLayoutMetrics.gap + FlowLayoutMetrics.outerPadding * 2
        #expect(FlowLayoutMetrics.columnWidth(available: 3000) == FlowLayoutMetrics.maxColumn)
        #expect(FlowLayoutMetrics.columnWidth(available: 1000) == (1000 - chrome) / 2)
        #expect(FlowLayoutMetrics.columnWidth(available: 300) == FlowLayoutMetrics.minColumn)
    }

    @Test func padHintsPointAtFinish() {
        #expect(WorkflowCopy.padFinishHint.contains("Finish"))
        #expect(WorkflowCopy.padSelectHint.contains("Edit"))
    }

    @Test func padFunnelCollapsesForLongListsOrNarrowSizes() {
        #expect(PadFunnelLayout.isCompact(fileCount: 6, narrow: false) == false)
        #expect(PadFunnelLayout.isCompact(fileCount: 7, narrow: false) == true)
        #expect(PadFunnelLayout.isCompact(fileCount: 0, narrow: true) == true)
    }
}

//
//  PadFunnelHeader.swift
//  CastSnip (iPad)
//
//  The Edit → Finish funnel above the Imported list: the two host lanes merge into one
//  edited episode, then an arrow into Finish. The lanes show the files checked in the list.
//  Owns no state; ImportedListView passes the lanes in.
//

import SwiftUI

struct PadFunnelHeader: View {
    let lanes: HostLanes
    let compact: Bool

    var body: some View {
        Group {
            if compact { strip } else { full }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, compact ? 8 : 12)
        .frame(maxWidth: .infinity)
    }

    private var full: some View {
        VStack(spacing: 6) {
            Text(WorkflowCopy.editLabel.uppercased())
                .font(.caption.weight(.semibold)).tracking(0.8).foregroundStyle(.blue)
            VStack(spacing: 8) {
                HostLaneView(lane: .a, file: lanes.a, isNext: false)
                HostLaneView(lane: .b, file: lanes.b, isNext: false)
            }
            MergeGraphic(vertical: true).frame(height: 40).padding(.horizontal, 60)
            Text("One edited episode")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Color.episodeLine.opacity(0.18), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.episodeLine.opacity(0.5)))
            FlowArrow(down: true).scaleEffect(0.8).frame(height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(WorkflowCopy.finishLabel.uppercased())
                    .font(.caption.weight(.semibold)).tracking(0.8).foregroundStyle(Color.finishLine)
                Text(WorkflowCopy.finishTitle).font(.headline)
                Text(WorkflowCopy.finishRows.map(\.title).joined(separator: " · ") + " → " + WorkflowCopy.encodeChip)
                    .font(.callout).foregroundStyle(.secondary)
                Text(WorkflowCopy.padFinishHint).font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.finishLine.opacity(0.5)))
            .accessibilityElement(children: .combine)
        }
    }

    private var strip: some View {
        HStack(spacing: 10) {
            HostLaneView(lane: .a, file: lanes.a, compact: true)
            HostLaneView(lane: .b, file: lanes.b, compact: true)
            FlowArrow().scaleEffect(0.7).frame(width: 48)
            Text("Finish")
                .font(.callout.weight(.bold))
                .foregroundStyle(.black.opacity(0.8))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.finishLine, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

//
//  EpisodeNotesView.swift
//  CastSnip
//
//  The attached episode notes in the multitrack editor's sidebar (topics with their
//  links and matched chapters), and the notes part of the chapter panel (topic popup,
//  link, one-click title options).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapters
import AutoEditKit
import SwiftUI

#if os(iOS)
struct LocalNotesMenuSection: View {
    let attach: (URL) -> Void

    var body: some View {
        if !LocalNotesFiles.shared.files.isEmpty {
            Section("In CastSnip") {
                ForEach(LocalNotesFiles.shared.files, id: \.self) { url in
                    Button(url.lastPathComponent) { attach(url) }
                }
            }
        }
    }
}
#endif

/// Sidebar "Notes" tab: the notes' topics in order, each with its links (click to open in
/// the browser) and the chapters it was matched to (click to select).
struct NotesPanel: View {
    let notes: EpisodeNotes
    let model: MultitrackEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                VStack(alignment: .leading, spacing: 0) {
                    Text(notes.fileName).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text("\(notes.topics.count) topics · attached \(notes.attached.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Replace Notes…") { model.chooseNotesFile() }
                    #if os(iOS)
                    LocalNotesMenuSection { model.attachPickedNotes(from: $0) }
                    #endif
                    Button("Match Topics to Chapters Again") { model.matchTopicsNow(force: true) }
                    Button("Fetch Article Titles") { model.fetchArticleTitles(refetch: true) }
                    Divider()
                    Button("Remove Notes", role: .destructive) { model.removeNotes() }
                } label: { Image(systemName: "ellipsis.circle") }
                .borderlessMenuStyle().fixedSize()
                .disabled(model.isBusy)
                .help("Replace, re-match, fetch article titles or remove the notes (the file is never changed)")
            }
            .padding(8)
            if model.fetchingArticleTitles {
                HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Fetching article titles…") }
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 8)
            }
            if model.chapters.isEmpty {
                Text("Find Chapters (or add some) to match these topics to chapters.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
            } else if !model.hasTranscript(model.plan?.sources ?? []) {
                Text("Topics are matched to chapters once the transcript is ready.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
            }
            Divider().padding(.top, 6)
            List {
                ForEach(Array(notes.topics.enumerated()), id: \.element.id) { i, t in
                    TopicRow(index: i, topic: t, notes: notes, model: model)
                }
            }
            .listStyle(.inset)
        }
    }
}

private struct TopicRow: View {
    let index: Int
    let topic: EpisodeNotes.Topic
    let notes: EpisodeNotes
    let model: MultitrackEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                Text(topic.heading).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if let seg = topic.segment, seg.caseInsensitiveCompare(topic.heading) != .orderedSame {
                    Text(seg).font(.caption2).padding(.horizontal, 4).background(Capsule().fill(.quaternary))
                }
            }
            if let title = notes.articleTitle(for: topic), title != topic.heading {
                Label(title, systemImage: "doc.richtext").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if !topic.body.isEmpty {
                Text(topic.body).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
            }
            ForEach(topic.links.prefix(4), id: \.url) { l in
                Button { if let u = URL(string: l.url) { PlatformWorkspace.open(u) } } label: {
                    Label(l.text, systemImage: "link").font(.caption).lineLimit(1).truncationMode(.middle)
                }
                .linkButtonStyle()
                .help((l.label.map { "\($0): " } ?? "") + l.url + "  (opens in your browser)")
            }
            if topic.links.count > 4 { Text("+\(topic.links.count - 4) more links").font(.caption2).foregroundStyle(.tertiary) }
            let matched = model.chapters.filter { $0.topicID == topic.id && $0.status != .rejected }
            if !matched.isEmpty {
                HStack(spacing: 4) {
                    ForEach(matched) { m in
                        Button { model.selectChapter(m.id, audition: false) } label: {
                            HStack(spacing: 2) {
                                Image(systemName: m.status == .accepted ? "checkmark.circle.fill" : "circle.dashed")
                                Text(MultitrackEditorModel.clock(model.displayTime(m)))
                                if m.topicSource != "user", let c = m.matchConfidence {
                                    Text(c, format: .percent.precision(.fractionLength(0)))
                                }
                            }
                            .font(.caption2).monospacedDigit()
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(EditPalette.chapter.opacity(0.25)))
                        }
                        .buttonStyle(.plain)
                        .help(m.topicSource == "user" ? "Chapter you put on this topic: click to select it" : "Chapter matched to this topic by what is said in it: click to select it")
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }
}

/// The selected chapter's notes topic (popup), link and one-click title options.
struct ChapterNotesSection: View {
    let mark: ChapterMark
    let model: MultitrackEditorModel
    /// The title field's draft follows an applied option.
    var onApply: (String) -> Void
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool
    #if os(iOS)
    var onURLFocus: (Bool) -> Void = { _ in }
    @State private var showsAllOptions = false
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            touchNotes
            #else
            macNotes
            #endif
        }
        .onAppear {
            urlDraft = mark.url ?? ""
            #if os(iOS)
            if let pending = model.pendingChapterURL, pending.id == mark.id { urlDraft = pending.text }
            #endif
            model.computeSpokenOptions(mark.id)
        }
        .onChange(of: model.titleRequestKey(for: mark.id)) { model.computeSpokenOptions(mark.id) }
        .onDisappear(perform: commitURL)
    }

    @ViewBuilder
    private var titleProgress: some View {
        if model.isGeneratingTitles(for: mark.id) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Finding chapter titles…")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    #if os(macOS)
    private var macNotes: some View {
        let options = model.titleOptions(for: mark)
        return VStack(alignment: .leading, spacing: 4) {
            if let notes = model.notes {
                HStack(spacing: 4) {
                    Picker("Topic", selection: Binding(get: { mark.topicID }, set: { model.setTopic(mark.id, to: $0) })) {
                        Text("No topic").tag(UUID?.none)
                        Divider()
                        ForEach(Array(notes.topics.enumerated()), id: \.element.id) { i, t in
                            Text("\(i + 1). \(t.heading)" + (t.id == mark.matchedTopicID ? "  (matched)" : "")).tag(Optional(t.id))
                        }
                    }
                    .help("The notes topic this chapter is about. Matched by what is said in the chapter; choose another here.")
                    .disabled(model.isBusy)
                    if mark.topicSource == "match", let c = mark.matchConfidence {
                        Text(c, format: .percent.precision(.fractionLength(0))).font(.caption).monospacedDigit()
                            .foregroundStyle(c < 0.35 ? .orange : .secondary)
                            .help(c < 0.35 ? "Weak match: check the topic" : "How clearly this chapter's words point at this topic")
                    } else if mark.topicSource == "user" {
                        Image(systemName: "person.fill.checkmark").foregroundStyle(.secondary).help("You chose this topic")
                    }
                }
                HStack(spacing: 4) {
                    let urlText = $urlDraft
                    TextField("Chapter link (URL)", text: urlText)
                        .textFieldStyle(.roundedBorder)
                        .focused($urlFocused)
                        .onSubmit(commitURL)
                        .onChange(of: urlFocused) { if !urlFocused { commitURL() } }
                        .onChange(of: mark.url) { if !urlFocused { urlDraft = mark.url ?? "" } }
                        .help("The chapter's link (written to the MP3 as the chapter URL). Filled from the topic's first link; type to change.")
                        .disabled(model.isBusy)
                    if let links = model.topic(for: mark)?.links, links.count > 1 || mark.urlEdited == true {
                        Menu {
                            if mark.urlEdited == true { Button("Use the Topic's Link") { model.useTopicLink(mark.id) } }
                            ForEach(links, id: \.url) { l in
                                Button((l.label.map { "\($0): " } ?? "") + l.text) { model.useLink(mark.id, l.url) }
                            }
                        } label: { Image(systemName: "link") }
                        .borderlessMenuStyle().fixedSize()
                        .help("Choose another of the topic's links")
                        .disabled(model.isBusy)
                    }
                    if let u = mark.url.flatMap(URL.init(string:)), !(mark.url ?? "").isEmpty {
                        Button { PlatformWorkspace.open(u) } label: { Image(systemName: "arrow.up.right.square") }
                            .buttonStyle(.borderless).help("Open the link in your browser")
                    }
                }
            }
            titleProgress
            if !options.isEmpty {
                Text("Title options").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(options) { o in
                    Button {
                        model.applyTitleOption(mark.id, o)
                        onApply(o.text)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: o.icon).frame(width: 14)
                            Text(o.text).lineLimit(1).truncationMode(.tail)
                            if let d = o.detail { Text(d).foregroundStyle(.tertiary).lineLimit(1) }
                            Spacer(minLength: 0)
                            if mark.title == o.text { Image(systemName: "checkmark").foregroundStyle(.green) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help(o.help + ". Click to use it as the title.")
                    .disabled(model.isBusy)
                }
            }
            if model.notes != nil, model.topic(for: mark).map({ model.notes?.articleTitle(for: $0) == nil && !$0.links.isEmpty }) == true {
                Button(model.fetchingArticleTitles ? "Fetching Article Titles…" : "Fetch Article Titles") { model.fetchArticleTitles() }
                    .disabled(model.fetchingArticleTitles)
                    .help("Fetch the linked articles' page titles (one request per link, no cookies)")
            }
        }
    }
    #else
    private var touchNotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                titleProgress
                ChapterTitleOptionRows(options: model.titleOptions(for: mark), selectedTitle: mark.title,
                                       showsAll: $showsAllOptions) { option in
                    model.applyTitleOption(mark.id, option)
                    onApply(option.text)
                }
                .disabled(model.isBusy)
                if model.notes != nil, model.topic(for: mark).map({ model.notes?.articleTitle(for: $0) == nil && !$0.links.isEmpty }) == true {
                    Button { model.fetchArticleTitles() } label: {
                        Text(model.fetchingArticleTitles ? "Fetching Article Titles…" : "Fetch Article Titles")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.fetchingArticleTitles || model.isBusy)
                }
            }
            .chapterDetailFrame("options")
            if let notes = model.notes {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Topic").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    touchTopic(notes)
                        .chapterDetailFrame("topic")
                }
                touchLink
                    .id("chapter-link")
                    .chapterDetailFrame("link")
            }
        }
    }

    private func topicName(_ topic: EpisodeNotes.Topic, index: Int) -> String {
        "\(index + 1). \(topic.heading)"
    }

    private func touchTopic(_ notes: EpisodeNotes) -> some View {
        let selected = notes.topics.enumerated().first { $0.element.id == mark.topicID }
        let name = selected.map { topicName($0.element, index: $0.offset) } ?? "No topic"
        let matched = mark.topicID != nil && mark.topicID == mark.matchedTopicID
        return Menu {
            Button { model.setTopic(mark.id, to: nil) } label: {
                if mark.topicID == nil { Label("No topic", systemImage: "checkmark") }
                else { Text("No topic") }
            }
            Divider()
            ForEach(Array(notes.topics.enumerated()), id: \.element.id) { index, topic in
                let heading = topicName(topic, index: index) + (topic.id == mark.matchedTopicID ? " (matched)" : "")
                Button { model.setTopic(mark.id, to: topic.id) } label: {
                    if topic.id == mark.topicID { Label(heading, systemImage: "checkmark") }
                    else { Text(heading) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(name)
                    .lineLimit(1).truncationMode(.tail)
                    .chapterDetailFrame("topicText")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if matched { Image(systemName: "checkmark.circle").font(.system(size: 18)).accessibilityHidden(true) }
                if mark.topicSource == "match", let confidence = mark.matchConfidence {
                    Text(confidence, format: .percent.precision(.fractionLength(0)))
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(confidence < 0.35 ? .orange : .secondary)
                        .lineLimit(1).fixedSize()
                } else if mark.topicSource == "user" {
                    Image(systemName: "person.fill.checkmark").font(.system(size: 18)).accessibilityHidden(true)
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 14))
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Topic, \(name)\(matched ? ", matched" : "")")
        .accessibilityValue(mark.topicSource == "match" ? mark.matchConfidence.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "" : "")
        .disabled(model.isBusy)
    }

    private var touchLink: some View {
        HStack(spacing: 4) {
            TextField("Chapter link (URL)", text: Binding(get: { urlDraft }, set: { text in
                urlDraft = text
                model.pendingChapterURL = (mark.id, text)
            }))
            .textFieldStyle(.plain)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($urlFocused)
            .onSubmit(commitURL)
            .onChange(of: urlFocused) {
                if !urlFocused { commitURL() }
                onURLFocus(urlFocused)
            }
            .onChange(of: mark.url) { if !urlFocused { urlDraft = mark.url ?? "" } }
            .padding(8)
            .frame(minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("Chapter link")
            .disabled(model.isBusy)
            if let links = model.topic(for: mark)?.links, links.count > 1 || mark.urlEdited == true {
                Menu {
                    if mark.urlEdited == true { Button("Use the Topic's Link") { model.useTopicLink(mark.id) } }
                    ForEach(links, id: \.url) { link in
                        Button((link.label.map { "\($0): " } ?? "") + link.text) { model.useLink(mark.id, link.url) }
                    }
                } label: {
                    Image(systemName: "link").font(.system(size: 20)).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("Choose chapter link")
                .disabled(model.isBusy)
            }
            if let url = mark.url.flatMap(URL.init(string:)), !(mark.url ?? "").isEmpty {
                Button { PlatformWorkspace.open(url) } label: {
                    Image(systemName: "arrow.up.right.square").font(.system(size: 20)).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open chapter link")
            }
        }
        .frame(maxWidth: .infinity)
    }
    #endif

    private func commitURL() {
        #if os(iOS)
        guard !model.isClosed, !model.isBusy, model.pendingChapterURL?.id == mark.id else { return }
        model.pendingChapterURL = nil
        #endif
        if urlDraft.trimmingCharacters(in: .whitespaces) != (mark.url ?? "") { model.setChapterURL(mark.id, to: urlDraft) }
    }
}

#if os(iOS)
/// The first title choices are always shown; the rest can be expanded in place.
struct ChapterTitleOptionRows: View {
    let options: [ChapterTitleOption]
    let selectedTitle: String
    @Binding var showsAll: Bool
    let apply: (ChapterTitleOption) -> Void

    var body: some View {
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Title options").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(showsAll ? options : Array(options.prefix(4))) { option in
                    Button { apply(option) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: option.icon).font(.system(size: 18)).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.text).font(.body).lineLimit(2)
                                Text(sourceLabel(option)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if option.text == selectedTitle {
                                Image(systemName: "checkmark").font(.system(size: 18)).foregroundStyle(.green)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(option.text == selectedTitle ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(option.help)
                    .accessibilityAddTraits(option.text == selectedTitle ? .isSelected : [])
                    .chapterDetailFrame("option-" + option.id)
                }
                if options.count > 4 {
                    Button { showsAll.toggle() } label: {
                        Label(showsAll ? "Less" : "More (\(options.count - 4))", systemImage: showsAll ? "chevron.up" : "chevron.down")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(showsAll ? "Less" : "More (\(options.count - 4))")
                    .chapterDetailFrame("more")
                }
            }
        }
    }

    private func sourceLabel(_ option: ChapterTitleOption) -> String {
        let source: String
        switch option.source {
        case .topic: source = "Topic heading"
        case .article: source = "Article title"
        case .articleFull: source = "Full article title"
        case .spoken: source = "Spoken phrase"
        case .generated: source = "Suggested title"
        }
        return option.detail.map { "\(source) · \($0)" } ?? source
    }
}
#endif

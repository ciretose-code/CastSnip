//
//  KeyboardShortcutsHelp.swift
//  CastSnip
//

import Foundation

enum KeyboardShortcutsHelp {
    static let text = """
    File
    ⌘O     Open
           Open Recent
           New Window
    ⌘S     Save
    ⌘⇧S    Save As
           Include ID3 tags
    ⌘W     Close window
           Close Episode

    View
    ⌘=     Zoom in
    ⌘-     Zoom out
    ⌘0     Zoom to fit
           Pinch or ⌘-scroll to zoom around the cursor
           ← / →  Pan the waveform by a quarter of the window (click it first)
           Multitrack editor: = / + / - zoom, ⌘0 fit, ← / → pan
    ⌥⌘I    Show / hide inspector (edit list in the multitrack editor)

    Playback
    Space  Play / Pause

    Chapters
    ⌘N     Add chapter at playhead
    ⌘T     Set start to playhead
    Delete Delete selected chapter
    ⌘[     Previous chapter
    ⌘]     Next chapter

    Multitrack editor: chapters
    ⌥⌘]    Next chapter (plays around it)
    ⌥⌘[    Previous chapter
    ⌘↩     Accept suggested chapter
    ⌥⌘⌫    Reject suggested chapter
    ⌥⌘←/→  Nudge chapter 0.5 s
    ⌘N     Add chapter at playhead
    ⌥⌘A    Attach (or replace) the episode notes

    Multitrack editor: edit type (mutes a dragged selection, or retypes the selected edit)
    ⌥F     Filler
    ⌥N     Noise
    ⌥C     Cough/sneeze
    ⌥P     Pop
    ⌥M     Other
    """
}

import Foundation

// SDK 4.1.0: the whole reference data of an ayah, from the public
// signed pack: its words with their units, the flags of each unit, its madd entries and every legal form, and the forms
// read in wasl across the ayah's boundaries. Read-only data for the app's own judge: the SDK never aligns these records
// with a take, never compares them with what was heard, and never reads them itself. The values come from quran-g2p and
// the dataset made with it, quran-tajweed-phonetics.

/// The class of a madd entry.
public enum TajweedMaddClass: String, Sendable, Hashable, CaseIterable {
    /// tabee'i, badal, ewad: 2 counts.
    case fixed2
    case muttasil
    /// munfasil, aared, silah kubra.
    case free
    case lazim
    /// A leen or ghunna length riding on a consonant, not on the madd ladder.
    case consonantLength = "consonant_length"
}

/// Whether a madd entry's length is fixed or free.
public enum TajweedMaddKind: String, Sendable, Hashable, CaseIterable {
    case fixed, free
}

/// How a form of a word begins: after a stop or at the start (`ibtida`), or continuing a reading (`wasl`).
public enum TajweedFormStart: String, Sendable, Hashable, CaseIterable {
    case ibtida, wasl
}

/// How a form of a word ends: a stop follows (`waqf`), or the reading goes on (`wasl`).
public enum TajweedFormEnd: String, Sendable, Hashable, CaseIterable {
    case waqf, wasl
}

/// The form's ending: `plain` exactly when it ends in wasl; at a stop `sukun`, `rawm` or `ishmam`.
public enum TajweedFormMode: String, Sendable, Hashable, CaseIterable {
    case plain, sukun, rawm, ishmam
}

/// What the reference expects at one unit of a word. Each class is the index of the head of the same name.
public struct TajweedReferenceUnitFlags: Sendable, Hashable {
    /// A shadda: the unit is the single consonant, held.
    public let geminate: Bool
    /// A qalqalah site of the release check: b, j, d, T or q with no vowel after it.
    public let qalqalahSite: Bool
    /// 0 none, 1 sughra, 2 kubra (`attr_qalqalah`).
    public let qalqalah: Int
    /// 0 none, 1 plain, 2 mushaddadah, 3 ikhfa, 4 idgham with ghunna (`attr_ghunna`).
    public let ghunna: Int
    /// 0 thin, 1 heavy, 2 low heavy (`attr_tafkheem`).
    public let tafkheem: Int
}

/// One madd entry of a word: a long vowel (or a length riding on a consonant) and the counts it may have.
public struct TajweedReferenceMadd: Sendable, Hashable {
    /// The index in the word's `units`.
    public let unit: Int
    public let maddClass: TajweedMaddClass
    public let kind: TajweedMaddKind
    /// The counts the rules allow, ascending, each 0 to 7.
    public let allowed: [Int]
    /// The counts a judge accepts, ascending (it may hold counts `allowed` does not).
    public let accepted: [Int]
    /// The count of the canonical reading.
    public let canonical: Int
    /// The unit is a long vowel on a madd letter (alef, waw or yeh madd, alef imala): the madd ladder applies only to these.
    public let maddLetter: Bool
}

/// One legal form of a word: its units (no word bar) under its boundary states.
public struct TajweedReferenceForm: Sendable, Hashable {
    public let start: TajweedFormStart
    public let end: TajweedFormEnd
    public let mode: TajweedFormMode
    /// The form is read in wasl across the ayah's boundary (only the first and the last word have such forms).
    public let crossAyah: Bool
    /// The khilaf reading the form belongs to, one of `names()`, or nil.
    public let wajh: String?
    public let units: [Int]
}

/// One phonetic word of an ayah.
public struct TajweedReferenceWord: Sendable, Hashable {
    /// The 0-based word, as `units()` numbers them.
    public let index: Int
    /// The index in `units()` of the word's first unit.
    public let offset: Int
    /// The word's units in the canonical reading: tokens.txt ids, no word bar. The bar after the word (all but the
    /// last) is `units()[offset + units.count]`.
    public let units: [Int]
    /// One per unit.
    public let flags: [TajweedReferenceUnitFlags]
    /// The word's madd entries, in unit order.
    public let madd: [TajweedReferenceMadd]
    /// Every legal form of the word, in the table's order, cross-ayah forms last.
    public let forms: [TajweedReferenceForm]
    /// A stop may follow this word (false between the letter names of a muqatta'at word).
    public let stoppableAfter: Bool
}

/// The forms read in wasl across an ayah's two boundaries.
public struct TajweedReferenceCrossAyah: Sendable, Hashable {
    /// The first word's forms read on from the previous ayah (each starts in wasl); empty for a surah's first ayah.
    public let previous: [TajweedReferenceForm]
    /// The last word's forms read on into the next ayah (each ends in wasl); empty for a surah's last ayah.
    public let next: [TajweedReferenceForm]
}

/// Contract 43.5.4: the canonical JSON of an ayah's record, as every SDK's tests compare it with the vectors (keys in
/// the tables' order, no whitespace, ASCII with no escapes, `null` for no wajh). The names are printable ASCII with no
/// quote or backslash (the reader refuses any other), so nothing needs escaping.
///
/// SDK 4.1.1: each string is built in short statements, one part at a time. In 4.1.0 `record` and `word` were one
/// expression each, a chain of `+` over interpolated strings and `map(...).joined(separator:)`, and Swift 6.2's type
/// checker (Xcode 26.1.1) gave up on both ("unable to type-check this expression in reasonable time"), so the SDK did
/// not compile there. The bytes are the same.
enum ReferenceJSON {
    static func record(surah: Int, ayah: Int, words: [TajweedReferenceWord], cross: TajweedReferenceCrossAyah) -> String {
        var s = "{\"surah\":\(surah),\"ayah\":\(ayah),\"words\":"
        s += list(words, word)
        s += ",\"crossAyah\":{\"previous\":"
        s += list(cross.previous, form)
        s += ",\"next\":"
        s += list(cross.next, form)
        s += "}}"
        return s
    }

    /// `[a,b,c]`: each item's JSON, comma separated.
    static func list<T>(_ items: [T], _ json: (T) -> String) -> String {
        var s = "["
        for (i, item) in items.enumerated() {
            if i > 0 { s += "," }
            s += json(item)
        }
        s += "]"
        return s
    }

    static func ints(_ a: [Int]) -> String { list(a) { (n: Int) -> String in String(n) } }

    static func word(_ w: TajweedReferenceWord) -> String {
        var s = "{\"index\":\(w.index),\"offset\":\(w.offset),\"units\":"
        s += ints(w.units)
        s += ",\"flags\":"
        s += list(w.flags, flags)
        s += ",\"madd\":"
        s += list(w.madd, madd)
        s += ",\"forms\":"
        s += list(w.forms, form)
        s += ",\"stoppableAfter\":\(w.stoppableAfter)}"
        return s
    }

    static func flags(_ f: TajweedReferenceUnitFlags) -> String {
        "{\"geminate\":\(f.geminate),\"qalqalahSite\":\(f.qalqalahSite),\"qalqalah\":\(f.qalqalah),\"ghunna\":\(f.ghunna),\"tafkheem\":\(f.tafkheem)}"
    }

    static func madd(_ m: TajweedReferenceMadd) -> String {
        var s = "{\"unit\":\(m.unit),\"maddClass\":\"\(m.maddClass.rawValue)\",\"kind\":\"\(m.kind.rawValue)\",\"allowed\":"
        s += ints(m.allowed)
        s += ",\"accepted\":"
        s += ints(m.accepted)
        s += ",\"canonical\":\(m.canonical),\"maddLetter\":\(m.maddLetter)}"
        return s
    }

    static func form(_ f: TajweedReferenceForm) -> String {
        var s = "{\"start\":\"\(f.start.rawValue)\",\"end\":\"\(f.end.rawValue)\",\"mode\":\"\(f.mode.rawValue)\",\"crossAyah\":\(f.crossAyah),\"wajh\":"
        if let wajh = f.wajh {
            s += "\"\(wajh)\""
        } else {
            s += "null"
        }
        s += ",\"units\":"
        s += ints(f.units)
        s += "}"
        return s
    }
}

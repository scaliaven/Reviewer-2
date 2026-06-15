import Foundation
import CryptoKit

/// The short verification fingerprint both the Host and Companion render
/// after deriving `K_pair`, so the user can confirm they agreed on the
/// same key and defeat a relay-position MITM that swapped pubkeys.
///
/// Implements docs/design/pairing.md §5.2 step 6:
///
/// ```
/// fp = SHA256( K_pair(32 raw bytes) || room_id(16 raw bytes) )[0:6]
/// ```
///
/// Both sides MUST render the fingerprint **identically** from these exact
/// bytes. We render the 6 fingerprint bytes as 6 English words — each byte
/// indexes a fixed 256-word table, so the rendering is deterministic,
/// reproducible, and order-preserving. The word list below is a
/// BIP-39-style list of short, phonetically distinct English words (the
/// first 256 entries of a hand-curated subset of the BIP-39 English
/// wordlist style: short, common, unambiguous when spoken aloud). The
/// table is frozen: changing it would change every device's rendered
/// fingerprint, so it is part of the wire/UX contract and may only change
/// behind a new `info` version (cf. §5.3 versioning note).
public enum PairingFingerprint {

    /// Number of leading SHA-256 bytes that form the fingerprint
    /// (docs/design/pairing.md §5.2 step 6: `[0:6]`).
    public static let byteCount = 6

    /// The raw 6 fingerprint bytes: `SHA256(K_pair || room_id)[0:6]`.
    ///
    /// - Parameters:
    ///   - kPair: the derived `K_pair` (its 32 raw key bytes).
    ///   - roomIDBytes: the 16 raw bytes of the room UUID.
    public static func bytes(kPair: SymmetricKey, roomIDBytes: Data) -> Data {
        var input = Data()
        kPair.withUnsafeBytes { input.append(contentsOf: $0) }   // 32 bytes
        input.append(roomIDBytes)                                // 16 bytes
        let digest = SHA256.hash(data: input)
        return Data(digest.prefix(byteCount))
    }

    /// The 6-word rendering of the fingerprint. Stable and identical on
    /// Host and Companion given the same `K_pair` and `room_id`.
    public static func words(kPair: SymmetricKey, roomIDBytes: Data) -> [String] {
        bytes(kPair: kPair, roomIDBytes: roomIDBytes).map { wordList[Int($0)] }
    }

    /// The human-readable string the UI shows: words joined by a single
    /// space. Both sides compare this verbatim.
    public static func rendered(kPair: SymmetricKey, roomIDBytes: Data) -> String {
        words(kPair: kPair, roomIDBytes: roomIDBytes).joined(separator: " ")
    }

    // MARK: - Word list (frozen 256-entry BIP-39-style English table)
    //
    // Index i (0...255) maps to fingerprint byte value i. The list is a
    // curated subset of short, common, phonetically-distinct English words
    // in the spirit of the BIP-39 English wordlist (publicly documented at
    // bips/bip-0039). It is intentionally fixed and exactly 256 long.
    static let wordList: [String] = [
        "able", "acid", "acorn", "actor", "adapt", "admit", "adobe", "adopt",
        "agent", "agree", "ahead", "aisle", "alarm", "album", "alert", "alien",
        "alley", "alloy", "alpha", "amber", "angel", "anger", "angle", "ankle",
        "apple", "apron", "arbor", "arena", "argue", "armor", "arrow", "ascot",
        "aspen", "atlas", "atom", "audio", "aunt", "avoid", "awake", "award",
        "bacon", "badge", "bagel", "baker", "bamboo", "banjo", "barge", "basil",
        "basin", "batch", "beach", "beam", "bean", "bear", "beard", "beaver",
        "berry", "bicep", "bingo", "birch", "bison", "blade", "blaze", "blend",
        "bliss", "block", "bloom", "board", "boast", "bonus", "boost", "booth",
        "brave", "bread", "brick", "brisk", "broad", "bronze", "brook", "brush",
        "bugle", "bunny", "cabin", "cable", "cacao", "cadet", "camel", "candy",
        "canoe", "canyon", "carat", "cargo", "carol", "carve", "cedar", "cello",
        "chalk", "charm", "chase", "cheek", "chess", "chief", "chime", "chord",
        "cider", "cinch", "civic", "claim", "clamp", "clash", "clay", "clerk",
        "cliff", "cloak", "clock", "clove", "clown", "coach", "cobra", "cocoa",
        "comet", "coral", "couch", "cover", "crane", "crate", "cream", "creek",
        "crisp", "crop", "crown", "crumb", "cube", "curve", "daisy", "dance",
        "dandy", "dawn", "decoy", "delta", "demo", "depot", "diary", "diner",
        "ditch", "dock", "dodge", "donor", "dough", "dove", "draft", "drama",
        "dream", "dress", "drift", "drink", "drum", "dryer", "dune", "eagle",
        "early", "earth", "easel", "ebony", "echo", "eel", "elbow", "elder",
        "elf", "elk", "ember", "emoji", "envoy", "epoch", "equal", "ether",
        "exile", "fable", "fairy", "fang", "farm", "fawn", "feast", "fence",
        "fern", "ferry", "fiber", "field", "finch", "fjord", "flame", "flare",
        "flask", "fleet", "flint", "float", "flock", "flour", "flute", "foam",
        "foggy", "forge", "fox", "frame", "frost", "fudge", "fungi", "gable",
        "galaxy", "gamma", "gecko", "gem", "ghost", "giant", "ginger", "glade",
        "glass", "glaze", "globe", "glove", "glyph", "gnome", "goblet", "golf",
        "gourd", "grape", "grass", "grid", "grove", "guava", "gulf", "guppy",
        "habit", "halo", "hammer", "harbor", "harp", "hawk", "hazel", "heron",
        "hippo", "hive", "hobby", "honey", "hotel", "hound", "ivory", "jaguar",
        "jewel", "jolly", "juice", "jumbo", "kayak", "kettle", "koala", "lemon",
    ]
}

import Foundation

/// 零依赖拼音转换与模糊匹配器（基于 CFStringTransform）
enum PinyinMatcher {
    static func makePinyinIndex(for text: String) -> (full: String, initials: String) {
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()

        let parts = latin.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let full = parts.joined()
        let initials = parts.compactMap { $0.first.map(String.init) }.joined()
        return (full, initials)
    }

    static func matches(query: String, item: AppItem) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return true }
        let compact = q.replacingOccurrences(of: " ", with: "")

        if item.name.lowercased().contains(q) { return true }
        if item.englishName.lowercased().contains(q) { return true }
        if item.pinyinFull.contains(compact) { return true }
        if item.pinyinInitials.contains(compact) { return true }
        return false
    }
}

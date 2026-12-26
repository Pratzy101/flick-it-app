// Checks the Share Extension's activation rule (from a built Info.plist) against sample shares,
// so "Flick-it shows up in the share sheet" is tested without tapping through Photos or Files.
// The sample shares mirror what hosts pass: Photos and Files give each selected item its own
// extension item; Safari gives one item with a link and the page title.
//
// Usage: swift Tools/check-share-rule.swift <path to FlickitShare.appex/Info.plist>
import Foundation

guard CommandLine.arguments.count == 2,
      let plist = NSDictionary(contentsOfFile: CommandLine.arguments[1]) as? [String: Any] else {
    print("usage: swift Tools/check-share-rule.swift <FlickitShare.appex/Info.plist>")
    exit(2)
}
let attributes = (plist["NSExtension"] as? [String: Any])?["NSExtensionAttributes"] as? [String: Any]
guard let rule = attributes?["NSExtensionActivationRule"] as? String else {
    print("FAIL: NSExtensionActivationRule is not a predicate string")
    exit(1)
}
guard !rule.contains("$("), !rule.contains("${") else {
    print("FAIL: the rule still holds an unexpanded build setting")
    exit(1)
}
let predicate = NSPredicate(format: rule)

func file(_ types: String...) -> [String: Any] { ["registeredTypeIdentifiers": types] }
func item(_ attachments: [String: Any]...) -> [String: Any] { ["attachments": attachments] }
func separate(_ count: Int, _ attachment: [String: Any]) -> [[String: Any]] { (0..<count).map { _ in item(attachment) } }
func together(_ count: Int, _ attachment: [String: Any]) -> [[String: Any]] {
    [["attachments": Array(repeating: attachment, count: count)]]
}

let photo = file("public.heic", "public.jpeg")
let video = file("com.apple.quicktime-movie")
let pdf = file("com.adobe.pdf")
let text = file("public.plain-text")
let zip = file("public.zip-archive")
let link = file("public.url")
let folder = file("public.folder")

let cases: [(name: String, items: [[String: Any]], shows: Bool)] = [
    ("one photo", [item(photo)], true),
    ("3 photos from Photos (one item each)", separate(3, photo), true),
    ("3 photos in one item", together(3, photo), true),
    ("20 photos from Photos", separate(20, photo), true),
    ("21 photos from Photos", separate(21, photo), false),
    ("21 photos in one item", together(21, photo), false),
    ("photo, video, PDF, zip from Files", [item(photo), item(video), item(pdf), item(zip)], true),
    ("plain text", [item(text)], true),
    ("Safari page: link and title", [item(link, text)], true),
    ("3 links", separate(3, link), true),
    ("a folder", [item(folder)], false),
    ("2 photos and a folder", separate(2, photo) + [item(folder)], false),
    ("nothing", [], false),
    ("an item with no attachments", [item()], false),
]

var failures = 0
for test in cases {
    let shows = predicate.evaluate(with: ["extensionItems": test.items])
    let verdict = shows == test.shows ? "ok  " : "FAIL"
    if shows != test.shows { failures += 1 }
    print("\(verdict) \(test.name): \(shows ? "shows" : "hidden")")
}
print(failures == 0 ? "share rule: all \(cases.count) cases pass" : "share rule: \(failures) of \(cases.count) cases FAILED")
exit(failures == 0 ? 0 : 1)

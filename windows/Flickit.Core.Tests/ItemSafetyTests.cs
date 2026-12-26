namespace Flickit.Core.Tests;

/// <summary>What a desk card may open (D43): only web links, and never a file that runs code.</summary>
static class ItemSafetyTests
{
    [Test]
    public static void CodeRunningFilesAreRevealed()
    {
        string[] reveal =
        [
            @"C:\Users\me\Downloads\Flick-it\setup.exe", "install.MSI", "run.ps1", "a.BAT", "b.cmd", "c.vbs",
            "d.js", "e.hta", "f.scr", "link.lnk", "site.url", "g.reg", "h.chm", "disk.iso", "disk.vhdx",
            "addin.xll", "app.appinstaller", "x.settingcontent-ms", "tool.jar", "script.py", "run.sh",
            "Mac.app", "pkg.dmg",
        ];
        foreach (var name in reveal) Assert.True(ItemSafety.ShouldRevealInsteadOfOpen(name), name);
    }

    [Test]
    public static void TrickyNamesFailSafe()
    {
        Assert.True(ItemSafety.ShouldRevealInsteadOfOpen("setup.exe."), "trailing dot (Windows drops it)");
        Assert.True(ItemSafety.ShouldRevealInsteadOfOpen("setup.exe "), "trailing space");
        Assert.True(ItemSafety.ShouldRevealInsteadOfOpen("notes.txt:evil.exe"), "alternate data stream");
        Assert.True(ItemSafety.ShouldRevealInsteadOfOpen(""), "no name");
        Assert.True(ItemSafety.ShouldRevealInsteadOfOpen("photo.jpg.exe"), "double extension");
    }

    [Test]
    public static void OrdinaryItemsOpen()
    {
        string[] open = ["photo.heic", "IMG_0001.JPG", "clip.mov", "notes.pdf", "text.txt", "sheet.xlsx", "README", "exe"];
        foreach (var name in open) Assert.True(!ItemSafety.ShouldRevealInsteadOfOpen(name), name);
    }

    [Test]
    public static void OnlyValidWebLinksOpen()
    {
        Assert.True(ItemSafety.IsSafeWebLink(new Uri("https://example.com/a")), "https");
        Assert.True(ItemSafety.IsSafeWebLink(new Uri("http://example.com:8080/")), "http with port");
        Assert.True(!ItemSafety.IsSafeWebLink(null), "null");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("file:///C:/Windows/System32/calc.exe")), "file");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("ms-msdt:/id")), "custom scheme");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("javascript:alert(1)")), "javascript");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("https://user:pw@example.com/")), "user info");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("/relative", UriKind.Relative)), "relative");
        Assert.True(!ItemSafety.IsSafeWebLink(new Uri("https://example.com/" + new string('a', LinkPolicy.MaxLength))), "too long");
    }
}

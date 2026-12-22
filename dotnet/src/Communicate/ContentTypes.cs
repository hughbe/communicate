namespace Communicate;

/// <summary>
/// Uniform type identifiers for common kinds of content, and helpers for working with them.
/// </summary>
/// <remarks>
/// Communicate labels content with Apple's uniform type identifiers so that the Swift package
/// can use them directly. Apps can also use their own identifiers, such as
/// <c>com.example.score-update</c>. Windows has no registry of these identifiers, so
/// <see cref="IsText(string)"/>, <see cref="IsImage(string)"/>, <see cref="IsAudio(string)"/> and
/// <see cref="IsVideo(string)"/> only know the types listed here.
/// </remarks>
public static class ContentTypes
{
    /// <summary>UTF-8 text.</summary>
    public const string Utf8PlainText = "public.utf8-plain-text";
    /// <summary>Text in an unspecified encoding.</summary>
    public const string PlainText = "public.plain-text";
    /// <summary>JSON.</summary>
    public const string Json = "public.json";
    /// <summary>HTML.</summary>
    public const string Html = "public.html";
    /// <summary>XML.</summary>
    public const string Xml = "public.xml";
    /// <summary>Comma-separated values.</summary>
    public const string CommaSeparatedText = "public.comma-separated-values-text";
    /// <summary>Markdown.</summary>
    public const string Markdown = "net.daringfireball.markdown";
    /// <summary>PNG image.</summary>
    public const string Png = "public.png";
    /// <summary>JPEG image.</summary>
    public const string Jpeg = "public.jpeg";
    /// <summary>GIF image.</summary>
    public const string Gif = "com.compuserve.gif";
    /// <summary>HEIC image, the format iPhone cameras use.</summary>
    public const string Heic = "public.heic";
    /// <summary>TIFF image.</summary>
    public const string Tiff = "public.tiff";
    /// <summary>BMP image.</summary>
    public const string Bmp = "com.microsoft.bmp";
    /// <summary>WebP image.</summary>
    public const string WebP = "org.webmproject.webp";
    /// <summary>SVG image.</summary>
    public const string Svg = "public.svg-image";
    /// <summary>PDF document.</summary>
    public const string Pdf = "com.adobe.pdf";
    /// <summary>ZIP archive.</summary>
    public const string Zip = "public.zip-archive";
    /// <summary>MPEG-4 video.</summary>
    public const string Mpeg4Movie = "public.mpeg-4";
    /// <summary>QuickTime video.</summary>
    public const string QuickTimeMovie = "com.apple.quicktime-movie";
    /// <summary>MPEG-4 video in Apple's variant, with the extension <c>m4v</c>.</summary>
    public const string AppleMpeg4Movie = "com.apple.m4v-video";
    /// <summary>MP3 audio.</summary>
    public const string Mp3 = "public.mp3";
    /// <summary>MPEG-4 audio with the extension <c>m4a</c>, the format iPhones record in.</summary>
    public const string AppleMpeg4Audio = "com.apple.m4a-audio";
    /// <summary>WAV audio.</summary>
    public const string Wav = "com.microsoft.waveform-audio";
    /// <summary>Bytes of no particular type.</summary>
    public const string Data = "public.data";

    private static readonly HashSet<string> TextTypes = new(StringComparer.Ordinal)
    {
        "public.text", PlainText, Utf8PlainText, "public.utf16-plain-text", "public.utf16-external-plain-text",
        Json, Html, Xml, CommaSeparatedText, Markdown, "public.source-code", "public.yaml",
    };

    private static readonly HashSet<string> ImageTypes = new(StringComparer.Ordinal)
    {
        "public.image", Png, Jpeg, Gif, Heic, "public.heif", Tiff, Bmp, WebP, Svg,
    };

    private static readonly HashSet<string> AudioTypes = new(StringComparer.Ordinal)
    {
        "public.audio", Mp3, AppleMpeg4Audio, "public.mpeg-4-audio", "public.aac-audio", Wav,
    };

    private static readonly HashSet<string> VideoTypes = new(StringComparer.Ordinal)
    {
        "public.movie", "public.video", Mpeg4Movie, AppleMpeg4Movie, QuickTimeMovie,
    };

    private static readonly Dictionary<string, string> Extensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ["txt"] = Utf8PlainText, ["json"] = Json, ["html"] = Html, ["htm"] = Html, ["xml"] = Xml,
        ["csv"] = CommaSeparatedText, ["md"] = Markdown, ["png"] = Png, ["jpg"] = Jpeg, ["jpeg"] = Jpeg,
        ["gif"] = Gif, ["heic"] = Heic, ["heif"] = "public.heif", ["tif"] = Tiff, ["tiff"] = Tiff, ["bmp"] = Bmp,
        ["webp"] = WebP, ["svg"] = Svg, ["pdf"] = Pdf, ["zip"] = Zip, ["mp4"] = Mpeg4Movie,
        ["m4v"] = AppleMpeg4Movie, ["mov"] = QuickTimeMovie, ["mp3"] = Mp3, ["m4a"] = AppleMpeg4Audio, ["wav"] = Wav,
    };

    /// <summary>
    /// The content type for a file extension, with or without the leading dot, or
    /// <see cref="Data"/> if the extension is not known.
    /// </summary>
    public static string FromFileExtension(string extension) =>
        Extensions.GetValueOrDefault(extension.TrimStart('.'), Data);

    /// <summary>Whether content of this type is text, so <see cref="Message.Text"/> can read it.</summary>
    public static bool IsText(string contentType) => TextTypes.Contains(contentType);

    /// <summary>Whether content of this type is an image.</summary>
    public static bool IsImage(string contentType) => ImageTypes.Contains(contentType);

    /// <summary>Whether content of this type is sound without a picture.</summary>
    public static bool IsAudio(string contentType) => AudioTypes.Contains(contentType);

    /// <summary>Whether content of this type is a video.</summary>
    public static bool IsVideo(string contentType) => VideoTypes.Contains(contentType);
}

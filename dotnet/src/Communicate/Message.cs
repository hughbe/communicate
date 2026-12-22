using System.Text;
using System.Diagnostics.CodeAnalysis;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using System.Text.RegularExpressions;

namespace Communicate;

/// <summary>
/// A piece of content sent between two communicators.
/// </summary>
/// <remarks>
/// Every message carries a <see cref="ContentType"/> so the receiver knows what
/// <see cref="Content"/> holds, an optional <see cref="Name"/> such as a file name, and
/// free-form <see cref="Metadata"/>. Create messages with the static helpers, such as
/// <see cref="FromText(string)"/> and <see cref="FromFileAsync(string, CancellationToken)"/>.
/// </remarks>
public sealed partial record Message
{
    private static readonly IReadOnlyDictionary<string, string> NoMetadata = new Dictionary<string, string>();

    /// <summary>Creates a message.</summary>
    /// <param name="contentType">A uniform type identifier for the content, such as one of the <see cref="ContentTypes"/> constants.</param>
    /// <param name="content">The message's bytes.</param>
    /// <param name="name">A name for the content, such as a file name.</param>
    /// <param name="metadata">App-defined key-value pairs.</param>
    public Message(
        string contentType,
        ReadOnlyMemory<byte> content,
        string? name = null,
        IReadOnlyDictionary<string, string>? metadata = null)
    {
        ArgumentException.ThrowIfNullOrEmpty(contentType);
        ContentType = contentType;
        Content = content;
        Name = name;
        Metadata = metadata ?? NoMetadata;
    }

    /// <summary>A uniform type identifier that says what <see cref="Content"/> holds, such as <c>public.png</c>.</summary>
    public string ContentType { get; init; }

    /// <summary>The message's bytes.</summary>
    public ReadOnlyMemory<byte> Content { get; init; }

    /// <summary>
    /// A name for the content, such as the file name of a file. A device can send any text as the
    /// name, so use <see cref="FileName"/> to save a file.
    /// </summary>
    public string? Name { get; init; }

    /// <summary>
    /// <see cref="Name"/> without folders or characters that file names can't have, or
    /// <see langword="null"/> if nothing is left. It can't lead out of the folder you save to, but a
    /// file with the same name may be there already.
    /// </summary>
    public string? FileName
    {
        get
        {
            var last = Name?.Split('/', '\\')[^1] ?? "";
            var allowed = string.Concat(last.Select(character => char.IsControl(character) || "<>:\"|?*".Contains(character) ? '-' : character));
            var name = allowed.Trim().TrimEnd('.', ' ');
            if (name.Length == 0)
            {
                return null;
            }
            // Windows opens a device instead of a file for these names, whatever their extension.
            return ReservedName().IsMatch(name) ? $"_{name}" : name;
        }
    }

    [GeneratedRegex(@"^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\.|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex ReservedName();

    /// <summary>Extra key-value pairs for the app to use.</summary>
    public IReadOnlyDictionary<string, string> Metadata { get; init; }

    // Creating messages

    /// <summary>A message that holds UTF-8 text.</summary>
    public static Message FromText(string text) =>
        new(ContentTypes.Utf8PlainText, Encoding.UTF8.GetBytes(text));

    /// <summary>A message that holds a value serialized as JSON.</summary>
    [RequiresUnreferencedCode("JSON serialization of arbitrary types needs reflection. Use the JsonTypeInfo overload in trimmed or native AOT apps.")]
    [RequiresDynamicCode("JSON serialization of arbitrary types needs reflection. Use the JsonTypeInfo overload in trimmed or native AOT apps.")]
    public static Message FromJson<T>(T value, JsonSerializerOptions? options = null) =>
        new(ContentTypes.Json, JsonSerializer.SerializeToUtf8Bytes(value, options));

    /// <summary>A message that holds a value serialized as JSON with source-generated metadata.</summary>
    public static Message FromJson<T>(T value, JsonTypeInfo<T> typeInfo) =>
        new(ContentTypes.Json, JsonSerializer.SerializeToUtf8Bytes(value, typeInfo));

    /// <summary>A message that holds encoded image data.</summary>
    /// <param name="data">The encoded image, such as the bytes of a PNG file.</param>
    /// <param name="contentType">The image format of <paramref name="data"/>. Defaults to PNG.</param>
    /// <param name="name">A name for the image, such as its file name.</param>
    public static Message FromImage(ReadOnlyMemory<byte> data, string contentType = ContentTypes.Png, string? name = null) =>
        new(contentType, data, name);

    /// <summary>A message that holds bytes of no particular type.</summary>
    public static Message FromBytes(ReadOnlyMemory<byte> data, string? name = null) =>
        new(ContentTypes.Data, data, name);

    /// <summary>
    /// A message that holds the contents of a file. The content type comes from the file
    /// extension, and the name from the file name.
    /// </summary>
    public static async Task<Message> FromFileAsync(string path, CancellationToken cancellationToken = default)
    {
        var data = await File.ReadAllBytesAsync(path, cancellationToken).ConfigureAwait(false);
        return new Message(ContentTypes.FromFileExtension(Path.GetExtension(path)), data, Path.GetFileName(path));
    }

    // Reading messages

    /// <summary>
    /// The content as text, or <see langword="null"/> if the content type is not a text type. JSON and
    /// text files count as text too, so check <see cref="Name"/> first if your app treats files differently.
    /// </summary>
    public string? Text => ContentTypes.IsText(ContentType) ? Encoding.UTF8.GetString(Content.Span) : null;

    /// <summary>Whether the content is an image.</summary>
    public bool IsImage => ContentTypes.IsImage(ContentType);

    /// <summary>Whether the content is sound without a picture.</summary>
    public bool IsAudio => ContentTypes.IsAudio(ContentType);

    /// <summary>Whether the content is a video.</summary>
    public bool IsVideo => ContentTypes.IsVideo(ContentType);

    /// <summary>Deserializes the content as JSON.</summary>
    [RequiresUnreferencedCode("JSON deserialization of arbitrary types needs reflection. Use the JsonTypeInfo overload in trimmed or native AOT apps.")]
    [RequiresDynamicCode("JSON deserialization of arbitrary types needs reflection. Use the JsonTypeInfo overload in trimmed or native AOT apps.")]
    public T? ReadJson<T>(JsonSerializerOptions? options = null) =>
        JsonSerializer.Deserialize<T>(Content.Span, options);

    /// <summary>Deserializes the content as JSON with source-generated metadata.</summary>
    public T? ReadJson<T>(JsonTypeInfo<T> typeInfo) =>
        JsonSerializer.Deserialize(Content.Span, typeInfo);

    /// <summary>The content type, size, name and metadata, for logging.</summary>
    public override string ToString()
    {
        var parts = new List<string> { ContentType, $"{Content.Length} bytes" };
        if (Name is not null)
        {
            parts.Add($"name: {Name}");
        }
        if (Metadata.Count > 0)
        {
            parts.Add($"metadata: {string.Join(", ", Metadata.OrderBy(pair => pair.Key, StringComparer.Ordinal).Select(pair => $"{pair.Key}={pair.Value}"))}");
        }
        return $"Message({string.Join(", ", parts)})";
    }

    /// <summary>
    /// Whether two messages have the same content type, bytes, name and metadata.
    /// </summary>
    public bool Equals(Message? other) =>
        other is not null
        && ContentType == other.ContentType
        && Content.Span.SequenceEqual(other.Content.Span)
        && Name == other.Name
        && Metadata.Count == other.Metadata.Count
        && Metadata.All(pair => other.Metadata.TryGetValue(pair.Key, out var value) && value == pair.Value);

    /// <inheritdoc/>
    public override int GetHashCode() => HashCode.Combine(ContentType, Content.Length, Name);
}

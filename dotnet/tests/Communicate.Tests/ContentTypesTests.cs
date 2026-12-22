using Communicate;
using Xunit;

namespace Communicate.Tests;

public class ContentTypesTests
{
    // These identifiers are the ones that Apple's UTType gives for each extension.
    [Theory]
    [InlineData("m4a", "com.apple.m4a-audio", true, false)]
    [InlineData(".wav", "com.microsoft.waveform-audio", true, false)]
    [InlineData("MP3", "public.mp3", true, false)]
    [InlineData("mov", "com.apple.quicktime-movie", false, true)]
    [InlineData("mp4", "public.mpeg-4", false, true)]
    [InlineData("m4v", "com.apple.m4v-video", false, true)]
    [InlineData("heic", "public.heic", false, false)]
    [InlineData("unknown", "public.data", false, false)]
    public void Sound_and_video_are_recognized(string extension, string contentType, bool isAudio, bool isVideo)
    {
        var message = new Message(ContentTypes.FromFileExtension(extension), new byte[] { 1 });
        Assert.Equal(contentType, message.ContentType);
        Assert.Equal(isAudio, message.IsAudio);
        Assert.Equal(isVideo, message.IsVideo);
    }
}

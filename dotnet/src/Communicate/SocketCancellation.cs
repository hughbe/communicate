using System.Net.Sockets;

namespace Communicate;

/// <summary>
/// Reports cancelled network operations as cancelled on Windows.
/// </summary>
/// <remarks>
/// When a token is cancelled while .NET is starting an operation on a socket, Windows aborts the
/// operation and .NET throws a <see cref="SocketException"/>, or an <see cref="IOException"/> that
/// contains one. Callers expect an <see cref="OperationCanceledException"/>.
/// </remarks>
internal static class SocketCancellation
{
    /// <summary>Waits for an operation that <paramref name="cancellationToken"/> was passed to.</summary>
    public static async ValueTask<T> ReportCancellationAsync<T>(this ValueTask<T> operation, CancellationToken cancellationToken)
    {
        try
        {
            return await operation.ConfigureAwait(false);
        }
        catch (Exception exception) when (IsCancellation(exception, cancellationToken))
        {
            throw new OperationCanceledException(exception.Message, exception, cancellationToken);
        }
    }

    /// <inheritdoc cref="ReportCancellationAsync{T}"/>
    public static async ValueTask ReportCancellationAsync(this ValueTask operation, CancellationToken cancellationToken)
    {
        try
        {
            await operation.ConfigureAwait(false);
        }
        catch (Exception exception) when (IsCancellation(exception, cancellationToken))
        {
            throw new OperationCanceledException(exception.Message, exception, cancellationToken);
        }
    }

    private static bool IsCancellation(Exception exception, CancellationToken cancellationToken) =>
        cancellationToken.IsCancellationRequested
        && (exception as SocketException ?? exception.InnerException as SocketException)?.SocketErrorCode == SocketError.OperationAborted;
}

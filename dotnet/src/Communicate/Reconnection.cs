using System.Net.Sockets;

namespace Communicate;

/// <summary>How often to try to connect again after a connection drops.</summary>
/// <remarks>
/// The default policy keeps trying for between two and four minutes, depending on how quickly each
/// try fails.
/// </remarks>
public sealed record ReconnectionPolicy
{
    /// <summary>How many times to try before giving up.</summary>
    public int MaximumAttempts { get; init; } = 12;

    /// <summary>How long each try may take.</summary>
    public TimeSpan AttemptTimeout { get; init; } = TimeSpan.FromSeconds(10);

    /// <summary>The longest wait between two tries.</summary>
    public TimeSpan MaximumDelay { get; init; } = TimeSpan.FromSeconds(15);

    /// <summary>
    /// How long to wait before a try, counting from 1. The first starts at once, and the waits after
    /// that are 1, 2, 4 and 8 seconds and so on, up to <see cref="MaximumDelay"/>.
    /// </summary>
    public TimeSpan DelayBeforeAttempt(int attempt)
    {
        if (attempt <= 1)
        {
            return TimeSpan.Zero;
        }
        var delay = TimeSpan.FromSeconds(1 << Math.Min(attempt - 2, 20));
        return delay < MaximumDelay ? delay : MaximumDelay;
    }
}

/// <summary>Why a device couldn't be connected to again.</summary>
public enum ReconnectionError
{
    /// <summary>The other device made the connection, so only it can connect again.</summary>
    NotPossible,
    /// <summary>A different device answered.</summary>
    DifferentDevice,
    /// <summary>One of the devices no longer trusts the other, so the user has to pair them again.</summary>
    PairingNeeded,
    /// <summary>
    /// The connection dropped again within seconds each time it was made, as often as the policy
    /// allows. The other app may be failing.
    /// </summary>
    KeepsDropping,
}

/// <summary>A device couldn't be connected to again, and trying more often won't help.</summary>
public sealed class ReconnectionException : Exception
{
    /// <summary>Creates an exception for <paramref name="error"/>.</summary>
    public ReconnectionException(ReconnectionError error)
        : base(error switch
        {
            ReconnectionError.NotPossible => "This device can't make the connection again.",
            ReconnectionError.DifferentDevice => "A different device answered.",
            ReconnectionError.PairingNeeded => "The devices need to be paired again.",
            ReconnectionError.KeepsDropping => "The connection keeps dropping.",
            _ => error.ToString(),
        })
    {
        Error = error;
    }

    /// <summary>What went wrong.</summary>
    public ReconnectionError Error { get; }
}

public sealed partial class Connection
{
    /// <summary>Makes a new connection to the same place, or null if the other device made this one.</summary>
    private Func<CancellationToken, Task<Connection>>? redial;

    /// <summary>If this connection replaced one that dropped, the number of the try that made it and when it did.</summary>
    private (int Attempt, long Time)? reopened;

    /// <summary>A connection that lasts for less time than this counts as another failed try.</summary>
    private const long ShortestUsefulConnection = 10_000;

    /// <summary>
    /// Whether an exception means that a connection was cut off, for example because a device left
    /// the network, went to sleep or quit the app. Connecting again may work.
    /// </summary>
    /// <remarks>
    /// It returns <see langword="false"/> for a cancelled operation and for a device that broke the
    /// protocol. The other device's app may also have failed: an exception in its handler looks the
    /// same from here. Pass it only exceptions that came from a connection.
    /// </remarks>
    public static bool IsDrop(Exception exception) => exception
        is SocketException
        or IOException { InnerException: SocketException }
        or ProtocolException { Error: ProtocolError.EndedWithoutGoodbye };

    /// <summary>Connects to the same device again after this connection dropped.</summary>
    /// <remarks>
    /// <para>
    /// It keeps trying, with longer and longer waits, until it reaches the device or
    /// <paramref name="policy"/> runs out. The new connection is ready for messages. A message that
    /// was on its way when the old connection dropped may not have arrived, and it isn't sent again.
    /// Dispose the old connection yourself.
    /// </para>
    /// <para>
    /// If a connection that this method made drops within ten seconds, the next call carries on
    /// counting the tries and waiting longer, so that calling it in a loop doesn't go on for ever.
    /// </para>
    /// <para>
    /// The user is never asked for a code. If the device that answers has another
    /// <see cref="PublicIdentity"/>, or no longer trusts this one, it throws a
    /// <see cref="ReconnectionException"/> at once.
    /// </para>
    /// </remarks>
    /// <param name="trustedDevices">The list that the devices paired with, or null if the app doesn't pair.</param>
    /// <param name="policy">How often to try.</param>
    /// <param name="onAttempt">Called before each try with its number, starting from 1.</param>
    /// <param name="cancellationToken">Stops trying.</param>
    /// <returns>A new connection to the same device.</returns>
    /// <exception cref="ReconnectionException">Trying again won't help.</exception>
    /// <exception cref="SocketException">The last try didn't reach the device.</exception>
    /// <exception cref="ProtocolException">The last try reached a device that didn't answer in time or broke the protocol.</exception>
    public async Task<Connection> ReconnectAsync(
        TrustedDevices? trustedDevices,
        ReconnectionPolicy? policy = null,
        Action<int>? onAttempt = null,
        CancellationToken cancellationToken = default)
    {
        if (redial is null)
        {
            throw new ReconnectionException(ReconnectionError.NotPossible);
        }
        policy ??= new ReconnectionPolicy();
        var first = reopened is { } made && Environment.TickCount64 - made.Time < ShortestUsefulConnection ? made.Attempt + 1 : 1;
        if (first > policy.MaximumAttempts)
        {
            throw new ReconnectionException(ReconnectionError.KeepsDropping);
        }
        for (var attempt = first; ; attempt++)
        {
            await Task.Delay(policy.DelayBeforeAttempt(attempt), cancellationToken).ConfigureAwait(false);
            onAttempt?.Invoke(attempt);
            try
            {
                var connection = await ReopenAsync(redial, trustedDevices, policy.AttemptTimeout, cancellationToken).ConfigureAwait(false);
                connection.reopened = (attempt, Environment.TickCount64);
                return connection;
            }
            catch (Exception exception) when (attempt < policy.MaximumAttempts && !cancellationToken.IsCancellationRequested && IsWorthRetrying(exception))
            {
            }
        }
    }

    private static bool IsWorthRetrying(Exception exception) =>
        IsDrop(exception)
        || exception is ProtocolException { Error: ProtocolError.HandshakeTimedOut }
        // The other device closed the connection while it was starting or stopping.
        || exception is PairingException { Error: PairingError.Stopped };

    /// <summary>Makes a connection that is ready for messages, and checks that it reached the same device.</summary>
    private async Task<Connection> ReopenAsync(Func<CancellationToken, Task<Connection>> redial, TrustedDevices? trustedDevices, TimeSpan timeout, CancellationToken cancellationToken)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        limit.CancelAfter(timeout);
        Connection? connection = null;
        try
        {
            connection = await redial(limit.Token).ConfigureAwait(false);
            if (!connection.Device.Identity.Equals(Device.Identity))
            {
                throw new ReconnectionException(ReconnectionError.DifferentDevice);
            }
            if (trustedDevices is not null)
            {
                if (!trustedDevices.Contains(Device.Identity))
                {
                    throw new ReconnectionException(ReconnectionError.PairingNeeded);
                }
                await connection.PairWithoutCodeAsync(trustedDevices, limit.Token).ConfigureAwait(false);
            }
            cancellationToken.ThrowIfCancellationRequested();
            return connection;
        }
        catch (Exception exception)
        {
            if (connection is not null)
            {
                await connection.DisposeAsync().ConfigureAwait(false);
            }
            if (exception is OperationCanceledException && !cancellationToken.IsCancellationRequested)
            {
                throw new ProtocolException(ProtocolError.HandshakeTimedOut);
            }
            if (exception is PairingException { Error: PairingError.NotTrusted })
            {
                throw new ReconnectionException(ReconnectionError.PairingNeeded);
            }
            throw;
        }
    }
}

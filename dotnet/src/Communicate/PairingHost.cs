using System.Globalization;
using System.Security.Cryptography;

namespace Communicate;

/// <summary>A device that is waiting for the user to type a code on it.</summary>
public sealed class PairingRequest
{
    internal PairingRequest(RemoteDevice device, string code)
    {
        Device = device;
        Code = code;
    }

    /// <summary>The device that asked. Its name isn't verified, because any device can claim any name.</summary>
    public RemoteDevice Device { get; }

    /// <summary>The code to show. The user types it on the other device.</summary>
    public string Code { get; }

    /// <summary>Completes with the reason if this device refuses the request while it is open.</summary>
    internal TaskCompletionSource<PairingError> Refusal { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}

/// <summary>Lets devices connect to this one only after the user has paired them.</summary>
/// <remarks>
/// <para>
/// Make one for the whole app and call <see cref="AdmitAsync"/> first in the handler that you pass to
/// <see cref="Communicator.HostAsync"/>. It returns once the device at the other end is one that
/// the user has paired. The other device calls <see cref="Connection.PairAsync"/>.
/// </para>
/// <code>
/// var pairing = new PairingHost(new TrustedDevices(path));
/// pairing.RequestsChanged += (_, _) => ShowCodes(pairing.Requests);
/// await communicator.HostAsync(async (connection, cancellationToken) =>
/// {
///     var device = await pairing.AdmitAsync(connection, cancellationToken);
///     await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
///     {
///         Console.WriteLine($"{device.Name}: {message.Text}");
///     }
/// });
/// </code>
/// <para>
/// When a new device connects, <see cref="Requests"/> holds the code to show. The user types it on
/// the other device. The code is never sent, and a wrong one tells the other device only that it was
/// wrong.
/// </para>
/// <para>
/// Anyone on the network can ask to pair, so guessing is limited: a device can try three codes on
/// each connection, all devices together can try ten wrong codes in ten minutes, and three devices
/// can wait at once. A code is shown for five minutes at most.
/// </para>
/// <para>Several threads can use the host at once.</para>
/// </remarks>
/// <param name="trustedDevices">The devices that can connect without a code. A device that pairs is added.</param>
public sealed class PairingHost(TrustedDevices trustedDevices)
{
    /// <summary>
    /// How many wrong codes are accepted from all devices together within
    /// <see cref="WrongCodePeriod"/>. After that no device can pair for a while, so that a program on
    /// the network can't connect again and again until it guesses a code.
    /// </summary>
    internal const int WrongCodeLimit = 10;

    /// <summary>How many devices can wait for a code at once.</summary>
    internal const int RequestLimit = 3;

    /// <summary>How long a wrong code counts towards <see cref="WrongCodeLimit"/>.</summary>
    internal static readonly TimeSpan WrongCodePeriod = TimeSpan.FromMinutes(10);

    private readonly Lock gate = new();
    /// <summary>When each wrong code was tried, by a key that is unique to the attempt.</summary>
    private readonly Dictionary<object, long> wrongCodes = [];
    private List<PairingRequest> requests = [];

    /// <summary>Raised after <see cref="Requests"/> changes, on any thread.</summary>
    public event EventHandler? RequestsChanged;

    /// <summary>The devices that can connect without a code.</summary>
    public TrustedDevices TrustedDevices { get; } = trustedDevices;

    /// <summary>Whether devices that aren't trusted can ask to pair. Trusted devices can connect either way.</summary>
    public bool AcceptsNewDevices { get; set; } = true;

    /// <summary>How long a code is shown.</summary>
    internal TimeSpan CodeLifetime { get; init; } = TimeSpan.FromMinutes(5);

    /// <summary>The devices that are waiting for a code, oldest first. Show each one's code to the user.</summary>
    public IReadOnlyList<PairingRequest> Requests
    {
        get
        {
            lock (gate)
            {
                return requests;
            }
        }
    }

    /// <summary>Turns down a device that is waiting for a code.</summary>
    public void Decline(PairingRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        Refuse(request, PairingError.Declined);
    }

    /// <summary>Waits until the device at the other end of a connection is trusted.</summary>
    /// <remarks>
    /// Call it once, before you send or receive messages. If the devices already trust each other it
    /// returns straight away. Otherwise it adds to <see cref="Requests"/> and waits for the user to
    /// type the code. If it throws, the connection is closed, so let the exception end your handler.
    /// </remarks>
    /// <returns>The device, which is now one of the <see cref="TrustedDevices"/>.</returns>
    /// <exception cref="PairingException">The device didn't pair.</exception>
    /// <exception cref="ProtocolException">The other side broke the protocol.</exception>
    public async Task<TrustedDevice> AdmitAsync(Connection connection, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(connection);
        try
        {
            return await PairAsync(connection, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception exception)
        {
            if (exception is PairingException { Error: PairingError.NotPaired })
            {
                await connection.TryRefusePairingAsync(PairingError.NotPaired, cancellationToken).ConfigureAwait(false);
            }
            // Gives the reason time to arrive.
            await connection.FinishAfterFailureAsync(cancellationToken).ConfigureAwait(false);
            throw;
        }
    }

    private async Task<TrustedDevice> PairAsync(Connection connection, CancellationToken cancellationToken)
    {
        var device = connection.Device;
        var hello = await connection.ReceivePairingAsync(Pairing.ReplyTimeout, cancellationToken).ConfigureAwait(false);
        if (hello.Type != PairingMessage.Request)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
        if (hello.Trusted == true && TrustedDevices.TryRecognize(device, out var trusted))
        {
            await connection.SendPairingAsync(new() { Type = PairingMessage.Accepted }, cancellationToken).ConfigureAwait(false);
            return trusted;
        }
        if (hello.CanEnterCode == false)
        {
            await connection.SendPairingAsync(PairingMessage.Refuse(PairingError.NotTrusted), cancellationToken).ConfigureAwait(false);
            throw new PairingException(PairingError.NotTrusted);
        }

        // A device that lost its connection may be asking again.
        foreach (var earlier in Requests.Where(earlier => earlier.Device.Identity.Equals(device.Identity)))
        {
            Refuse(earlier, PairingError.Expired);
        }
        var code = RandomNumberGenerator.GetInt32(1_000_000).ToString($"D{Pairing.CodeLength}", CultureInfo.InvariantCulture);
        var request = new PairingRequest(device, code);
        if (!TryOpen(request))
        {
            await connection.SendPairingAsync(PairingMessage.Refuse(PairingError.Unavailable), cancellationToken).ConfigureAwait(false);
            throw new PairingException(PairingError.Unavailable);
        }

        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var checking = Task.FromException<TrustedDevice>(new PairingException(PairingError.Stopped));
        try
        {
            await connection.SendPairingAsync(new() { Type = PairingMessage.CodeNeeded, AttemptsLeft = Pairing.AttemptsPerCode }, cancellationToken).ConfigureAwait(false);
            checking = CheckCodesAsync(request, connection, stop.Token);
            if (await Task.WhenAny(checking, request.Refusal.Task, Task.Delay(CodeLifetime, stop.Token)).ConfigureAwait(false) != checking)
            {
                cancellationToken.ThrowIfCancellationRequested();
                Refuse(request, PairingError.Expired);
            }
            if (!request.Refusal.Task.IsCompleted)
            {
                return await checking.ConfigureAwait(false);
            }
            var reason = await request.Refusal.Task.ConfigureAwait(false);
            await connection.SendPairingAsync(PairingMessage.Refuse(reason), cancellationToken).ConfigureAwait(false);
            // The other device closes the connection when it reads that, which ends the check.
            await Task.WhenAny(checking, Task.Delay(Pairing.ClosingTimeout, cancellationToken)).ConfigureAwait(false);
            throw new PairingException(reason);
        }
        finally
        {
            Close(request);
            await stop.CancelAsync().ConfigureAwait(false);
            await ((Task)checking).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    /// <summary>Checks codes until one is right.</summary>
    private async Task<TrustedDevice> CheckCodesAsync(PairingRequest request, Connection connection, CancellationToken cancellationToken)
    {
        for (var attemptsLeft = Pairing.AttemptsPerCode - 1; ; attemptsLeft--)
        {
            var share = (await connection.ReceivePairingAsync(cancellationToken).ConfigureAwait(false)).ValueOf(PairingMessage.Share);
            var attempt = new object();
            // Count the attempt now. A device that hangs up before it sends its proof may have used
            // this one to test a guess.
            if (!TryCount(attempt))
            {
                await connection.SendPairingAsync(PairingMessage.Refuse(PairingError.Unavailable), cancellationToken).ConfigureAwait(false);
                throw new PairingException(PairingError.Unavailable);
            }
            var exchange = connection.CreateCodeExchange(request.Code, CodeExchangeRole.ShowsCode);
            var proof = exchange.CreateProof(share);
            await connection.SendPairingAsync(new() { Type = PairingMessage.Share, Value = exchange.Share.ToArray() }, cancellationToken).ConfigureAwait(false);

            var answer = (await connection.ReceivePairingAsync(Pairing.ReplyTimeout, cancellationToken).ConfigureAwait(false)).ValueOf(PairingMessage.Proof);
            if (proof.Matches(answer))
            {
                var trusted = Accept(request, attempt);
                await connection.SendPairingAsync(new() { Type = PairingMessage.Proof, Value = proof.Value.ToArray() }, cancellationToken).ConfigureAwait(false);
                return trusted;
            }
            await connection.SendPairingAsync(new() { Type = PairingMessage.WrongCode, AttemptsLeft = attemptsLeft }, cancellationToken).ConfigureAwait(false);
            if (attemptsLeft == 0)
            {
                throw new PairingException(PairingError.TooManyWrongCodes);
            }
        }
    }

    /// <summary>
    /// Closes the request and trusts the device, if the request is still open. A request that was
    /// declined can't succeed.
    /// </summary>
    private TrustedDevice Accept(PairingRequest request, object attempt)
    {
        if (!Close(request))
        {
            throw new PairingException(PairingError.Stopped);
        }
        lock (gate)
        {
            // The attempt that was counted turned out to be right.
            wrongCodes.Remove(attempt);
        }
        return TrustedDevices.Trust(request.Device);
    }

    private bool TryOpen(PairingRequest request)
    {
        lock (gate)
        {
            if (!AcceptsNewDevices || HasTooManyWrongCodes() || requests.Count >= RequestLimit)
            {
                return false;
            }
            requests = [.. requests, request];
        }
        RequestsChanged?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private void Refuse(PairingRequest request, PairingError reason) => Close(request, reason);

    /// <summary>Closes a request and gives the reason if it is refused. Returns whether it was open.</summary>
    private bool Close(PairingRequest request, PairingError? refusal = null)
    {
        lock (gate)
        {
            if (!requests.Contains(request))
            {
                return false;
            }
            requests = [.. requests.Where(other => other != request)];
            if (refusal is { } reason)
            {
                request.Refusal.SetResult(reason);
            }
        }
        RequestsChanged?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private bool TryCount(object attempt)
    {
        lock (gate)
        {
            if (HasTooManyWrongCodes())
            {
                return false;
            }
            wrongCodes[attempt] = Environment.TickCount64;
            return true;
        }
    }

    private bool HasTooManyWrongCodes()
    {
        var oldest = Environment.TickCount64 - (long)WrongCodePeriod.TotalMilliseconds;
        foreach (var (attempt, time) in wrongCodes)
        {
            if (time < oldest)
            {
                wrongCodes.Remove(attempt);
            }
        }
        return wrongCodes.Count >= WrongCodeLimit;
    }
}

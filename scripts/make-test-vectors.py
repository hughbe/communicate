#!/usr/bin/env python3
"""Writes testdata/encryption.json, which the Swift and .NET tests both check themselves against.

This is a separate implementation of the calculations in Protocol.md that uses only Python's
standard library. It is slow and not safe against timing attacks, so use it for tests only.
"""

import hashlib
import hmac
import json
import pathlib

# P-256 (SEC 2, secp256r1).
P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
G = (
    0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
    0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5,
)


def add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    if p[0] == q[0]:
        if (p[1] + q[1]) % P == 0:
            return None
        slope = (3 * p[0] * p[0] - 3) * pow(2 * p[1], -1, P)
    else:
        slope = (q[1] - p[1]) * pow(q[0] - p[0], -1, P)
    x = (slope * slope - p[0] - q[0]) % P
    return x, (slope * (p[0] - x) - p[1]) % P


def multiply(scalar, point):
    result = None
    while scalar:
        if scalar & 1:
            result = add(result, point)
        point = add(point, point)
        scalar >>= 1
    return result


def lift(x):
    """The point with this x-coordinate and an even y-coordinate, or None if there is none."""
    if x >= P:
        return None
    square = (x * x * x - 3 * x + B) % P
    y = pow(square, (P + 1) // 4, P)
    if y * y % P != square:
        return None
    return x, y if y % 2 == 0 else P - y


def encode(point):
    return b"\x04" + point[0].to_bytes(32, "big") + point[1].to_bytes(32, "big")


def decode(data):
    return int.from_bytes(data[1:33], "big"), int.from_bytes(data[33:], "big")


def shared(scalar, point):
    return multiply(scalar, point)[0].to_bytes(32, "big")


# AES-256-GCM (FIPS 197, SP 800-38D).
def make_sbox():
    sbox = [0] * 256
    p = q = 1
    while True:
        p ^= (p << 1) & 0xFF ^ (0x1B if p & 0x80 else 0)
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        rotations = [((q << n) | (q >> (8 - n))) & 0xFF for n in range(5)]
        sbox[p] = rotations[0] ^ rotations[1] ^ rotations[2] ^ rotations[3] ^ rotations[4] ^ 0x63
        if p == 1:
            break
    sbox[0] = 0x63
    return sbox


SBOX = make_sbox()


def double(value):
    return (value << 1) & 0xFF ^ (0x1B if value & 0x80 else 0)


def aes_round_keys(key):
    words = [key[i : i + 4] for i in range(0, 32, 4)]
    constant = 1
    for i in range(8, 60):
        word = words[-1]
        if i % 8 == 0:
            word = bytes(SBOX[b] for b in word[1:] + word[:1])
            word = bytes([word[0] ^ constant]) + word[1:]
            constant = double(constant)
        elif i % 8 == 4:
            word = bytes(SBOX[b] for b in word)
        words.append(bytes(a ^ b for a, b in zip(words[-8], word)))
    return [b"".join(words[i : i + 4]) for i in range(0, 60, 4)]


def aes_block(round_keys, block):
    state = bytes(a ^ b for a, b in zip(block, round_keys[0]))
    for number, round_key in enumerate(round_keys[1:], 1):
        state = bytes(SBOX[state[(i + 4 * (i % 4)) % 16]] for i in range(16))
        if number < 14:
            mixed = []
            for column in range(0, 16, 4):
                a = state[column : column + 4]
                every = a[0] ^ a[1] ^ a[2] ^ a[3]
                mixed += [a[i] ^ every ^ double(a[i] ^ a[(i + 1) % 4]) for i in range(4)]
            state = bytes(mixed)
        state = bytes(a ^ b for a, b in zip(state, round_key))
    return state


def ghash(key, data):
    result = 0
    for i in range(0, len(data), 16):
        x = result ^ int.from_bytes(data[i : i + 16], "big")
        product, factor = 0, key
        for bit in range(127, -1, -1):
            if x >> bit & 1:
                product ^= factor
            factor = factor >> 1 ^ (0xE1 << 120 if factor & 1 else 0)
        result = product
    return result.to_bytes(16, "big")


def aes_gcm(key, nonce, plaintext, additional):
    round_keys = aes_round_keys(key)
    stream = b"".join(
        aes_block(round_keys, nonce + counter.to_bytes(4, "big"))
        for counter in range(2, 2 + (len(plaintext) + 15) // 16)
    )
    ciphertext = bytes(a ^ b for a, b in zip(plaintext, stream))

    def pad(data):
        return data + bytes(-len(data) % 16)

    lengths = (len(additional) * 8).to_bytes(8, "big") + (len(ciphertext) * 8).to_bytes(8, "big")
    hash_key = int.from_bytes(aes_block(round_keys, bytes(16)), "big")
    tag = ghash(hash_key, pad(additional) + pad(ciphertext) + lengths)
    mask = aes_block(round_keys, nonce + (1).to_bytes(4, "big"))
    return ciphertext + bytes(a ^ b for a, b in zip(tag, mask))


# The published test case 16 for AES-256-GCM checks the code above.
assert aes_gcm(
    bytes.fromhex("feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308"),
    bytes.fromhex("cafebabefacedbaddecaf888"),
    bytes.fromhex(
        "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
        "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39"
    ),
    bytes.fromhex("feedfacedeadbeeffeedfacedeadbeefabaddad2"),
).hex().endswith("76fc6ece0f4e1768cddf8853bb2d551b")


# ML-KEM-768 (FIPS 203). The numbered algorithms are the ones in the standard.
Q = 3329
ZETAS = [pow(17, int(f"{i:07b}"[::-1], 2), Q) for i in range(128)]
GAMMAS = [pow(17, 2 * int(f"{i:07b}"[::-1], 2) + 1, Q) for i in range(128)]


def ntt(f):  # Algorithm 9
    f, i, length = list(f), 1, 128
    while length >= 2:
        for start in range(0, 256, 2 * length):
            for j in range(start, start + length):
                t = ZETAS[i] * f[j + length] % Q
                f[j + length], f[j] = (f[j] - t) % Q, (f[j] + t) % Q
            i += 1
        length //= 2
    return f


def inverse_ntt(f):  # Algorithm 10
    f, i, length = list(f), 127, 2
    while length <= 128:
        for start in range(0, 256, 2 * length):
            for j in range(start, start + length):
                t = f[j]
                f[j], f[j + length] = (t + f[j + length]) % Q, ZETAS[i] * (f[j + length] - t) % Q
            i -= 1
        length *= 2
    return [x * 3303 % Q for x in f]


def multiply_ntts(f, g):  # Algorithm 11
    h = []
    for i in range(128):
        a0, a1, b0, b1 = f[2 * i], f[2 * i + 1], g[2 * i], g[2 * i + 1]
        h += [(a0 * b0 + a1 * b1 * GAMMAS[i]) % Q, (a0 * b1 + a1 * b0) % Q]
    return h


def add_all(polynomials):
    return [sum(values) % Q for values in zip(*polynomials)]


def pack(values, bits):  # Algorithm 5
    return sum(value << bits * i for i, value in enumerate(values)).to_bytes(32 * bits, "little")


def unpack(data, bits):  # Algorithm 6
    number = int.from_bytes(data, "little")
    return [number >> bits * i & (1 << bits) - 1 for i in range(256)]


def compress(values, bits):
    return [((value << bits) + Q // 2) // Q % (1 << bits) for value in values]


def decompress(values, bits):
    return [(value * Q + (1 << bits - 1)) >> bits for value in values]


def sample_ntt(seed):  # Algorithm 7
    stream, result = hashlib.shake_128(seed).digest(3 * 1024), []
    for i in range(0, len(stream), 3):
        a, b, c = stream[i : i + 3]
        result += [d for d in (a + 256 * (b % 16), b // 16 + 16 * c) if d < Q]
    return result[:256]


def sample_noise(seed, count):  # Algorithm 8 with eta = 2
    bits = unpack_bits(hashlib.shake_256(seed + bytes([count])).digest(128))
    return [(bits[i] + bits[i + 1] - bits[i + 2] - bits[i + 3]) % Q for i in range(0, 1024, 4)]


def unpack_bits(data):
    return [byte >> i & 1 for byte in data for i in range(8)]


def matrix(rho):
    return [[sample_ntt(rho + bytes([j, i])) for j in range(3)] for i in range(3)]


def kem_encrypt(public, message, randomness):  # Algorithm 14
    t = [unpack(public[384 * i : 384 * (i + 1)], 12) for i in range(3)]
    a = matrix(public[1152:])
    y = [ntt(sample_noise(randomness, i)) for i in range(3)]
    result = b""
    for i in range(3):
        product = inverse_ntt(add_all(multiply_ntts(a[j][i], y[j]) for j in range(3)))
        result += pack(compress(add_all([product, sample_noise(randomness, 3 + i)]), 10), 10)
    product = inverse_ntt(add_all(multiply_ntts(t[j], y[j]) for j in range(3)))
    v = add_all([product, sample_noise(randomness, 6), decompress(unpack(message, 1), 1)])
    return result + pack(compress(v, 4), 4)


def kem_keys(seed):  # Algorithm 16
    expanded = hashlib.sha3_512(seed[:32] + b"\3").digest()
    rho, sigma = expanded[:32], expanded[32:]
    a = matrix(rho)
    s = [ntt(sample_noise(sigma, i)) for i in range(3)]
    e = [ntt(sample_noise(sigma, 3 + i)) for i in range(3)]
    t = [add_all([*(multiply_ntts(a[i][j], s[j]) for j in range(3)), e[i]]) for i in range(3)]
    return b"".join(pack(x, 12) for x in t) + rho, s


def kem_encapsulate(public, message):  # Algorithm 17
    expanded = hashlib.sha3_512(message + hashlib.sha3_256(public).digest()).digest()
    return kem_encrypt(public, message, expanded[32:]), expanded[:32]


def kem_decapsulate(public, s, ciphertext):  # Algorithm 18, without the case of a bad ciphertext
    u = [decompress(unpack(ciphertext[320 * i : 320 * (i + 1)], 10), 10) for i in range(3)]
    v = decompress(unpack(ciphertext[960:], 4), 4)
    product = inverse_ntt(add_all(multiply_ntts(s[i], ntt(u[i])) for i in range(3)))
    message = pack(compress([(a - b) % Q for a, b in zip(v, product)], 1), 1)
    again, secret = kem_encapsulate(public, message)
    assert again == ciphertext
    return secret


def mac(key, data):
    return hmac.new(key, data, hashlib.sha256).digest()


def nonce(count):
    return bytes(4) + count.to_bytes(8, "big")


class Noise:
    """The symmetric state of the Noise Protocol Framework, revision 34, section 5.2."""

    def __init__(self, name, prologue):
        self.hash = name.ljust(32, b"\0") if len(name) <= 32 else hashlib.sha256(name).digest()
        self.chaining_key = self.hash
        self.key = None
        self.count = 0
        self.mix_hash(prologue)

    def mix_hash(self, data):
        self.hash = hashlib.sha256(self.hash + data).digest()

    def expand(self, secret):
        temporary = mac(self.chaining_key, secret)
        first = mac(temporary, b"\1")
        return first, mac(temporary, first + b"\2")

    def mix_key(self, secret):
        self.chaining_key, self.key = self.expand(secret)
        self.count = 0

    def encrypt(self, plaintext):
        if self.key:
            plaintext = aes_gcm(self.key, nonce(self.count), plaintext, self.hash)
            self.count += 1
        self.mix_hash(plaintext)
        return plaintext


def handshake(initiator, responder, payloads, kem_seed, kem_message):
    """Runs Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256 and returns its messages, hash and record keys."""
    (s_i, e_i), (s_r, e_r) = initiator, responder
    state = Noise(b"Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256", b"communicate 3")

    first = encode(multiply(e_i, G))
    state.mix_hash(first)
    kem_public, kem_secret = kem_keys(kem_seed)
    first += state.encrypt(kem_public)
    first += state.encrypt(b"")

    second = encode(multiply(e_r, G))
    state.mix_hash(second)
    state.mix_key(shared(e_r, multiply(e_i, G)))
    ciphertext, secret = kem_encapsulate(kem_public, kem_message)
    assert kem_decapsulate(kem_public, kem_secret, ciphertext) == secret
    second += state.encrypt(ciphertext)
    state.mix_key(secret)
    second += state.encrypt(encode(multiply(s_r, G)))
    state.mix_key(shared(s_r, multiply(e_i, G)))
    second += state.encrypt(payloads[1])

    third = state.encrypt(encode(multiply(s_i, G)))
    state.mix_key(shared(s_i, multiply(e_r, G)))
    third += state.encrypt(payloads[0])
    kem = {"seed": kem_seed, "publicKey": kem_public, "ciphertext": ciphertext, "sharedSecret": secret}
    return [first, second, third], state.hash, state.expand(b""), kem


def generator(code, binding):
    seed = mac(binding, b"communicate code generator\0" + code.encode())
    for counter in range(256):
        point = lift(int.from_bytes(mac(seed, bytes([counter])), "big"))
        if point:
            return point
    raise ValueError("No generator")


def code_exchange(code, binding, entering, showing):
    base = generator(code, binding)
    share_entering = shared(entering, base)
    share_showing = shared(showing, base)
    secret = shared(entering, lift(int.from_bytes(share_showing, "big")))
    assert secret == shared(showing, lift(int.from_bytes(share_entering, "big")))
    key = mac(binding, b"communicate code key\0" + secret + share_entering + share_showing)
    return {
        "code": code,
        "generator": base[0].to_bytes(32, "big").hex(),
        "enteringScalar": private_key(entering).hex(),
        "showingScalar": private_key(showing).hex(),
        "enteringShare": share_entering.hex(),
        "showingShare": share_showing.hex(),
        "enteringProof": mac(key, b"entering").hex(),
        "showingProof": mac(key, b"showing").hex(),
    }


def private_key(scalar):
    """The X9.63 form of a private key: the public key followed by the scalar."""
    return encode(multiply(scalar, G)) + scalar.to_bytes(32, "big")


def scalar(label):
    return int.from_bytes(hashlib.sha256(b"communicate test " + label).digest(), "big") >> 1


def main():
    initiator = scalar(b"initiator identity"), scalar(b"initiator ephemeral")
    responder = scalar(b"responder identity"), scalar(b"responder ephemeral")
    payloads = b'{"name":"A"}', b'{"name":"B"}'
    kem_seed = hashlib.sha512(b"communicate test KEM key").digest()
    kem_message = hashlib.sha256(b"communicate test KEM message").digest()
    messages, binding, (send_key, receive_key), kem = handshake(
        initiator, responder, payloads, kem_seed, kem_message
    )

    # Device A sends the text "Hi" as message 1 and says goodbye.
    def frame(kind, value):
        return bytes([kind]) + len(value).to_bytes(4, "big") + value

    frames = [
        frame(2, b'{"contentType":"public.utf8-plain-text","id":1,"length":2}'),
        frame(3, bytes([0, 0, 0, 1]) + b"Hi"),
        frame(4, b""),
    ]
    records = []
    for count, value in enumerate(frames):
        sealed = aes_gcm(send_key, nonce(count), value, b"")
        records.append(len(sealed).to_bytes(2, "big") + sealed)
    hello = frame(1, b'{"protocolName":"communicate","version":3}')

    vectors = {
        "handshake": {
            "initiatorIdentity": private_key(initiator[0]).hex(),
            "initiatorEphemeral": private_key(initiator[1]).hex(),
            "responderIdentity": private_key(responder[0]).hex(),
            "responderEphemeral": private_key(responder[1]).hex(),
            "kem": {name: value.hex() for name, value in kem.items()},
            "initiatorPayload": payloads[0].hex(),
            "responderPayload": payloads[1].hex(),
            "messages": [message.hex() for message in messages],
            "binding": binding.hex(),
            "initiatorSendKey": send_key.hex(),
            "initiatorReceiveKey": receive_key.hex(),
        },
        "session": {
            "initiatorStream": (hello + frame(5, messages[0]) + frame(5, messages[2]) + b"".join(records)).hex(),
            "responderStream": (hello + frame(5, messages[1])).hex(),
            "records": [record.hex() for record in records],
        },
        "codes": [
            code_exchange(code, binding, scalar(b"entering"), scalar(b"showing"))
            for code in ("000000", "123456", "987654", "\u00e9")
        ],
    }
    path = pathlib.Path(__file__).parent.parent / "testdata" / "encryption.json"
    path.write_text(json.dumps(vectors, indent=2) + "\n")
    print(f"Wrote {path.name}: messages of {[len(m) for m in messages]} bytes, "
          f"an initiator stream of {len(vectors['session']['initiatorStream']) // 2} bytes.")


if __name__ == "__main__":
    main()

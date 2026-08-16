# Is 33 MB/s the language, or my implementation? Four pure-Ruby unmask
# strategies, same input, same output (verified).
require 'benchmark'

KEY = [0xde, 0xad, 0xbe, 0xef].pack('C*')

def m_bytes(payload, key)   # naive
  kb = key.bytes
  payload.bytes.each_with_index.map { |b, i| b ^ kb[i & 3] }.pack('C*')
end

def m_word32(payload, key)  # current implementation
  len = payload.bytesize
  return payload if len.zero?
  if len >= 4
    words = len / 4
    kword = key.unpack1('N')
    data = payload.unpack("N#{words}")
    i = 0
    while i < words
      data[i] ^= kword
      i += 1
    end
    out = data.pack("N#{words}")
    rem = len - words * 4
    if rem > 0
      kb = key.bytes
      payload.byteslice(words * 4, rem).bytes.each_with_index { |b, j| out << (b ^ kb[j]).chr }
    end
    out
  else
    kb = key.bytes
    payload.bytes.each_with_index.map { |b, j| b ^ kb[j & 3] }.pack('C*')
  end
end

def m_setbyte(payload, key) # in-place byte loop on a dup
  out = payload.dup
  k0 = key.getbyte(0); k1 = key.getbyte(1); k2 = key.getbyte(2); k3 = key.getbyte(3)
  i = 0
  len = out.bytesize
  while i < len
    out.setbyte(i, out.getbyte(i) ^ k0); i += 1; break if i >= len
    out.setbyte(i, out.getbyte(i) ^ k1); i += 1; break if i >= len
    out.setbyte(i, out.getbyte(i) ^ k2); i += 1; break if i >= len
    out.setbyte(i, out.getbyte(i) ^ k3); i += 1
  end
  out
end

def m_bignum(payload, key)  # one C-level XOR over a Bignum
  len = payload.bytesize
  return payload if len.zero?
  reps = (len + 3) / 4
  stream = (key * reps).byteslice(0, len)
  a = payload.unpack1('H*').to_i(16)
  b = stream.unpack1('H*').to_i(16)
  [(a ^ b).to_s(16).rjust(len * 2, '0')].pack('H*')
end

# correctness
src = (0..255).to_a.pack('C*') * 5 + 'tail'.b
ref = m_bytes(src, KEY)
%i[m_word32 m_setbyte m_bignum].each do |m|
  ok = send(m, src, KEY) == ref
  abort "#{m} WRONG" unless ok
end
puts "all four agree\n\n"

puts format('%-10s %10s %10s %10s %10s', 'size', 'bytes', 'word32', 'setbyte', 'bignum')
[64, 143, 1024, 16 * 1024, 262_144].each do |size|
  payload = Random.bytes(size)
  masked = m_bytes(payload, KEY)
  iters = [3_000_000 / size, 300].max
  times = %i[m_bytes m_word32 m_setbyte m_bignum].map do |m|
    t = Benchmark.realtime { iters.times { send(m, masked, KEY) } }
    t * 1e6 / iters
  end
  puts format('%7d B  %8.2fus %8.2fus %8.2fus %8.2fus', size, *times)
end
puts
puts 'MB/s at 16KB:'
payload = Random.bytes(16 * 1024)
masked = m_bytes(payload, KEY)
%i[m_bytes m_word32 m_setbyte m_bignum].each do |m|
  t = Benchmark.realtime { 2000.times { send(m, masked, KEY) } }
  puts format('  %-10s %6.0f MB/s', m, 16 * 1024 * 2000 / t / 1e6)
end

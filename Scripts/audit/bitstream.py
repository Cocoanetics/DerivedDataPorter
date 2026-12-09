"""A reader for LLVM bitstream files, enough for the Swift driver's records: yields (block, code, operands, blob)."""
class Reader:
    def __init__(self, data):
        self.data, self.pos = data, 0
    def fixed(self, width):
        value, got = 0, 0
        while got < width:
            byte = self.data[self.pos >> 3]
            offset = self.pos & 7
            take = min(8 - offset, width - got)
            value |= ((byte >> offset) & ((1 << take) - 1)) << got
            got += take
            self.pos += take
        return value
    def vbr(self, width):
        value, shift = 0, 0
        high = 1 << (width - 1)
        while True:
            piece = self.fixed(width)
            value |= (piece & (high - 1)) << shift
            shift += width - 1
            if not piece & high: return value
    def align(self):
        self.pos = (self.pos + 31) & ~31

CHAR6 = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._'

def records(data):
    reader = Reader(data)
    reader.pos = 32
    info = {}                      # block id -> abbreviations from BLOCKINFO
    stack = [(None, 2, [])]        # block id, abbreviation width, abbreviations
    current = None                 # block id that BLOCKINFO records apply to
    end = len(data) * 8
    while reader.pos + stack[-1][1] <= end:
        block, width, abbrevs = stack[-1]
        code = reader.fixed(width)
        if code == 0:              # END_BLOCK
            reader.align()
            stack.pop()
            if not stack: return
        elif code == 1:            # ENTER_SUBBLOCK
            inner = reader.vbr(8)
            inner_width = reader.vbr(4)
            reader.align()
            reader.fixed(32)
            stack.append((inner, inner_width, list(info.get(inner, []))))
        elif code == 2:            # DEFINE_ABBREV
            count = reader.vbr(5)
            ops, index = [], 0
            while index < count:
                if reader.fixed(1):
                    ops.append(('literal', reader.vbr(8)))
                else:
                    encoding = reader.fixed(3)
                    if encoding in (1, 2):
                        ops.append(('fixed' if encoding == 1 else 'vbr', reader.vbr(5)))
                        index += 1
                        continue
                    ops.append(({3: 'array', 4: 'char6', 5: 'blob'}[encoding], 0))
                index += 1
            if block == 0: info.setdefault(current, []).append(ops)
            else: abbrevs.append(ops)
        elif code == 3:            # UNABBREV_RECORD
            record = reader.vbr(6)
            operands = [reader.vbr(6) for _ in range(reader.vbr(6))]
            if block == 0:
                if record == 1: current = operands[0]
            else:
                yield block, record, operands, None
        else:
            ops = abbrevs[code - 4]
            values, blob, index = [], None, 0
            def scalar(op):
                kind, width = op
                if kind == 'literal': return width
                if kind == 'fixed': return reader.fixed(width) if width else 0
                if kind == 'vbr': return reader.vbr(width) if width else 0
                if kind == 'char6': return ord(CHAR6[reader.fixed(6)])
            while index < len(ops):
                kind = ops[index][0]
                if kind == 'array':
                    length = reader.vbr(6)
                    values.append([scalar(ops[index + 1]) for _ in range(length)])
                    index += 2
                elif kind == 'blob':
                    length = reader.vbr(6)
                    reader.align()
                    start = reader.pos >> 3
                    blob = data[start:start + length]
                    reader.pos += length * 8
                    reader.align()
                    index += 1
                else:
                    values.append(scalar(ops[index]))
                    index += 1
            yield block, values[0], values[1:], blob

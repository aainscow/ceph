// -*- mode:C++; tab-width:8; c-basic-offset:2; indent-tabs-mode:nil -*-
// vim: ts=8 sw=2 sts=2 expandtab

#include "PGTransaction.h"
#include "osd_types.h"
#include "include/encoding.h"

namespace {
  enum class BufferUpdateTag : uint8_t {
  Write = 0,
  Zero = 1,
  CloneRange = 2,
  };

  uint64_t encoded_string_size(const std::string& s) {
    return sizeof(__u32) + s.size();
  }

  uint64_t encoded_hobject_size(const hobject_t& hoid) {
    return ceph::encoding_detail::struct_header_len() +
      encoded_string_size(hoid.get_key()) +
      sizeof(__u32) + hoid.oid.name.size() +
      sizeof(uint64_t) +
      sizeof(uint32_t) +
      sizeof(bool) +
      encoded_string_size(hoid.get_namespace()) +
      sizeof(uint64_t);
  }
}

uint64_t PGTransaction::ObjectOperation::get_encoded_bytes() const {
  uint64_t ret = sizeof(uint8_t);  // InitTag

  if (std::holds_alternative<Init::Clone>(init_type)) {
    ret += encoded_hobject_size(
      std::get<Init::Clone>(init_type).source);
  } else if (std::holds_alternative<Init::Rename>(init_type)) {
    ret += encoded_hobject_size(
      std::get<Init::Rename>(init_type).source);
  }

  ret += sizeof(bool) * 2;  // delete_first, clear_omap

  ret += sizeof(uint8_t);  // truncate optional
  if (truncate) {
    ret += sizeof(uint64_t) * 2;
  }

  // attr_updates: map count plus entries
  ret += sizeof(__u32);
  for (const auto &[key, value] : attr_updates) {
    ret += encoded_string_size(key);
    ret += sizeof(uint8_t);
    if (value) {
      ret += sizeof(__u32) + value->length();
    }
  }

  ret += sizeof(__u32);  // omap_updates
  for (const auto &[type, value] : omap_updates) {
    ret += sizeof(uint8_t);
    ret += sizeof(__u32) + value.length();
  }

  ret += sizeof(uint8_t);  // omap_header optional
  if (omap_header) {
    ret += sizeof(__u32) + omap_header->length();
  }

  ret += sizeof(uint8_t);  // updated_snaps optional
  if (updated_snaps) {
    ret += sizeof(__u32) +
      updated_snaps->first.size() * sizeof(snapid_t);
    ret += sizeof(__u32) +
      updated_snaps->second.size() * sizeof(snapid_t);
  }

  ret += sizeof(uint8_t);  // alloc_hint optional
  if (alloc_hint) {
    ret += sizeof(uint64_t) * 2 + sizeof(uint32_t);
  }

  ret += sizeof(__u32);  // buffer_updates
  for (auto it = buffer_updates.begin(); it != buffer_updates.end(); ++it) {
    ret += sizeof(uint64_t) * 2 + sizeof(uint8_t);
    const auto& bu = it.get_val();
    if (std::holds_alternative<BufferUpdate::Write>(bu)) {
      const auto& w = std::get<BufferUpdate::Write>(bu);
      ret += sizeof(__u32) + w.buffer.length() + sizeof(uint32_t);
    } else if (std::holds_alternative<BufferUpdate::CloneRange>(bu)) {
      const auto& c = std::get<BufferUpdate::CloneRange>(bu);
      ret += encoded_hobject_size(c.from) +
        sizeof(uint64_t) * 2;
    }
  }
  return ret;
}

uint64_t PGTransaction::get_encoded_bytes() const {
  uint64_t ret = ceph::encoding_detail::struct_header_len() +
    sizeof(__u32);  // op_map count
  for (const auto &[hoid, op] : op_map) {
    ret += encoded_hobject_size(hoid);
    ret += op.get_encoded_bytes();
  }
  return ret;
}

uint64_t PGTransaction::get_encoded_bytes_test() const {
  ceph::buffer::list bl;
  encode(bl);
  return bl.length();
}

  // Serialise/deserialise op_map for inter-zone replication.
  // obc_map holds live in-memory pointers and is intentionally NOT encoded;
  // the receiver reconstructs OBCs from its local object store.
void PGTransaction::encode(ceph::buffer::list &bl) const {
  ENCODE_START(1, 1, bl);
  encode(static_cast<uint32_t>(op_map.size()), bl);
  for (auto &[hoid, op] : op_map) {
    encode(hoid, bl);
    encode_op(op, bl);
  }
  ENCODE_FINISH(bl);
}

void PGTransaction::decode(ceph::buffer::list::const_iterator &bl) {
  DECODE_START(1, bl);
  ceph_assert(struct_v == 1);
  uint32_t n;
  decode(n, bl);
  op_map.clear();
  for (uint32_t i = 0; i < n; ++i) {
    hobject_t hoid;
    decode(hoid, bl);
    decode_op(op_map[hoid], bl);
  }
  DECODE_FINISH(bl);
}

void PGTransaction::encode_op(const ObjectOperation &op, ceph::buffer::list &bl) {
  using ceph::encode;

  InitTag tag;
  hobject_t src;
  if (std::holds_alternative<ObjectOperation::Init::None>(op.init_type)) {
    tag = InitTag::None;
  } else if (std::holds_alternative<ObjectOperation::Init::Create>(op.init_type)) {
    tag = InitTag::Create;
  } else if (std::holds_alternative<ObjectOperation::Init::Clone>(op.init_type)) {
    tag = InitTag::Clone;
    src = std::get<ObjectOperation::Init::Clone>(op.init_type).source;
  } else {
    tag = InitTag::Rename;
    src = std::get<ObjectOperation::Init::Rename>(op.init_type).source;
  }
  encode(static_cast<uint8_t>(tag), bl);
  if (tag == InitTag::Clone || tag == InitTag::Rename) {
    encode(src, bl);
  }

  encode(op.delete_first, bl);
  encode(op.clear_omap, bl);
  encode(op.truncate, bl);
  encode(op.attr_updates, bl);

  // omap_updates
  encode(static_cast<uint32_t>(op.omap_updates.size()), bl);
  for (auto &[utype, ubl] : op.omap_updates) {
    encode(static_cast<uint8_t>(utype), bl);
    encode(ubl, bl);
  }

  encode(op.omap_header, bl);
  encode(op.updated_snaps, bl);

  // alloc_hint
  encode(op.alloc_hint.has_value(), bl);
  if (op.alloc_hint) {
    encode(op.alloc_hint->expected_object_size, bl);
    encode(op.alloc_hint->expected_write_size, bl);
    encode(op.alloc_hint->flags, bl);
  }

  // buffer_updates: flat list of (off, len, type, payload)
  uint32_t nb = op.buffer_updates.size();
  encode(nb, bl);
  for (auto it = op.buffer_updates.begin(); it != op.buffer_updates.end(); ++it) {
    encode(it.get_off(), bl);
    encode(it.get_len(), bl);
    const ObjectOperation::BufferUpdateType &bu = it.get_val();
    if (std::holds_alternative<ObjectOperation::BufferUpdate::Write>(bu)) {
      encode(static_cast<uint8_t>(BufferUpdateTag::Write), bl);
      auto &w = std::get<ObjectOperation::BufferUpdate::Write>(bu);
      encode(w.buffer, bl);
      encode(w.fadvise_flags, bl);
    } else if (std::holds_alternative<ObjectOperation::BufferUpdate::Zero>(bu)) {
      encode(static_cast<uint8_t>(BufferUpdateTag::Zero), bl);
    // len already encoded above; no extra payload
    } else {
      encode(static_cast<uint8_t>(BufferUpdateTag::CloneRange), bl);
      auto &c = std::get<ObjectOperation::BufferUpdate::CloneRange>(bu);
      encode(c.from, bl);
      encode(c.offset, bl);
      encode(c.len, bl);
    }
  }
}

void PGTransaction::decode_op(ObjectOperation &op, ceph::buffer::list::const_iterator &bl) {
  using ceph::decode;

  uint8_t rawtag; decode(rawtag, bl);
  auto tag = static_cast<InitTag>(rawtag);
  ceph_assert(tag == InitTag::None || tag == InitTag::Create ||
              tag == InitTag::Clone || tag == InitTag::Rename);
  if (tag == InitTag::None) {
    op.init_type = ObjectOperation::Init::None{};
  } else if (tag == InitTag::Create) {
    op.init_type = ObjectOperation::Init::Create{};
  } else if (tag == InitTag::Clone) {
    hobject_t src; decode(src, bl);
    op.init_type = ObjectOperation::Init::Clone{src};
  } else {
    hobject_t src; decode(src, bl);
    op.init_type = ObjectOperation::Init::Rename{src};
  }

  decode(op.delete_first, bl);
  decode(op.clear_omap, bl);
  decode(op.truncate, bl);
  decode(op.attr_updates, bl);

  uint32_t n; 
  decode(n, bl);
  op.omap_updates.resize(n);
  for (uint32_t i = 0; i < n; ++i) {
    uint8_t rawtype; 
    decode(rawtype, bl);
    op.omap_updates[i].first = static_cast<OmapUpdateType>(rawtype);
    decode(op.omap_updates[i].second, bl);
  }

  decode(op.omap_header, bl);
  decode(op.updated_snaps, bl);

  bool has_alloc; 
  decode(has_alloc, bl);
  if (has_alloc) {
    ObjectOperation::alloc_hint_t ah;
    decode(ah.expected_object_size, bl);
    decode(ah.expected_write_size, bl);
    decode(ah.flags, bl);
    op.alloc_hint = ah;
  }

  uint32_t nb; 
  decode(nb, bl);
  for (uint32_t i = 0; i < nb; ++i) {
    uint64_t off, len; 
    decode(off, bl); 
    decode(len, bl);
    uint8_t raw_btype;
    decode(raw_btype, bl);
    auto btype = static_cast<BufferUpdateTag>(raw_btype);
    ceph_assert(btype == BufferUpdateTag::Write || btype == BufferUpdateTag::Zero ||
                btype == BufferUpdateTag::CloneRange);
    if (btype == BufferUpdateTag::Write) {
      ceph::buffer::list buf;
      decode(buf, bl);
      uint32_t flags;
      decode(flags, bl);
      op.buffer_updates.insert(off, len, ObjectOperation::BufferUpdate::Write{buf, flags});
    } else if (btype == BufferUpdateTag::Zero) {
      op.buffer_updates.insert(off, len, ObjectOperation::BufferUpdate::Zero{len});
    } else {
      hobject_t from;
      decode(from, bl);
      uint64_t src_off, src_len;
      decode(src_off, bl); 
      decode(src_len, bl);
      op.buffer_updates.insert(off, len, ObjectOperation::BufferUpdate::CloneRange{from, src_off, src_len});
    }
  }
}

// -*- mode:C++; tab-width:8; c-basic-offset:2; indent-tabs-mode:nil -*-
// vim: ts=8 sw=2 sts=2 expandtab

/*
 * Ceph - scalable distributed file system
 *
 * Copyright (C) 2016 Red Hat
 *
 * This is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License version 2.1, as published by the Free Software
 * Foundation.  See file COPYING.
 *
 */

#include <gtest/gtest.h>
#include "osd/PGTransaction.h"
#include "osd/ECMsgTypes.h"

using namespace std;

TEST(pgtransaction, simple)
{
  hobject_t h;
  PGTransaction t;
  ASSERT_TRUE(t.empty());
  t.nop(h);
  ASSERT_FALSE(t.empty());
  unsigned num = 0;
  t.safe_create_traverse(
    [&](const pair<const hobject_t, PGTransaction::ObjectOperation> &p) {
      ASSERT_EQ(p.first, h);
      using T = PGTransaction::ObjectOperation::Init;
      ASSERT_TRUE(std::holds_alternative<T::None>(p.second.init_type));
      ++num;
    });
  ASSERT_EQ(num, 1u);
}

TEST(pgtransaction, get_encoded_bytes)
{
  auto verify = [](PGTransaction& t) {
    // Include payload and representative metadata: the fast size calculation
    // must match the bytes produced by the real PGTransaction encoding.
    ceph::buffer::list encoded;
    t.encode(encoded);
    EXPECT_EQ(t.get_encoded_bytes(), encoded.length());
    EXPECT_EQ(t.get_encoded_bytes(), t.get_encoded_bytes_test());
  };

  hobject_t h(object_t("test-object"), "test-key", 1, 42, 7, "test-ns");

  {
    PGTransaction t;
    t.nop(h);
    verify(t);
  }
  {
    PGTransaction t;
    t.create(h);
    ceph::buffer::list data;
    data.append_zero(8192);
    t.write(h, 4096, data.length(), data, 0);
    t.zero(h, 12288, 4096);
    t.truncate(h, 4096);
    ceph::buffer::list attr;
    attr.append("attribute");
    t.setattr(h, "test.attr", attr);
    t.rmattr(h, "removed.attr");
    ceph::buffer::list omap;
    omap.append("omap");
    t.omap_setkeys(h, omap);
    ceph::buffer::list header;
    header.append("header");
    t.omap_setheader(h, header);
    t.set_alloc_hint(h, 65536, 8192, 1);
    verify(t);
  }
  {
    PGTransaction t;
    hobject_t source(object_t("clone-source"), "", 1, 42, 7, "test-ns");
    hobject_t target(object_t("clone-target"), "", CEPH_NOSNAP, 43, 7, "test-ns");
    t.clone(target, source);
    t.clone_range(source, target, 4096, 4096, 8192);
    verify(t);
  }
  {
    PGTransaction t;
    hobject_t source = h.make_temp_hobject("rename-source");
    hobject_t target(object_t("rename-target"), "", CEPH_NOSNAP, 43, 7, "test-ns");
    t.rename(target, source);
    verify(t);
  }
  {
    PGTransaction t;
    t.remove(h);
    verify(t);
  }
  {
    PGTransaction t;
    t.omap_clear(h);
    verify(t);
  }
  {
    PGTransaction t;
    hobject_t snap_h(object_t("snap-object"), "", CEPH_NOSNAP, 42, 7, "test-ns");
    t.update_snaps(
      snap_h,
      std::set<snapid_t>{snapid_t(1), snapid_t(2)},
      std::set<snapid_t>{snapid_t(3)});
    verify(t);
  }
}

TEST(pgtransaction, zone_replicate_decode_tracks_transaction_bytes)
{
  hobject_t h(object_t("test-object"), "test-key", 1, 42, 7, "test-ns");
  auto t = std::make_shared<PGTransaction>();
  t->create(h);
  ceph::buffer::list data;
  data.append_zero(8192);
  t->write(h, 4096, data.length(), data, 0);

  ECZoneReplicateOp wire(
    pg_shard_t(0, shard_id_t(0)),
    42,
    osd_reqid_t(),
    h,
    pg_stat_t(),
    t,
    eversion_t(),
    eversion_t(),
    eversion_t(),
    std::vector<pg_log_entry_t>(),
    std::nullopt,
    std::set<hobject_t>(),
    std::set<hobject_t>());

  ceph::buffer::list encoded;
  wire.encode(encoded);

  ECZoneReplicateOp decoded;
  auto wire_p = encoded.cbegin();
  decoded.decode(wire_p);
  ASSERT_NE(decoded.t, nullptr);
  EXPECT_EQ(decoded.transaction_bytes, t->get_encoded_bytes());
  EXPECT_EQ(decoded.transaction_bytes, t->get_encoded_bytes_test());
}

TEST(pgtransaction, sub_write_reply_round_trips_transaction_bytes)
{
  ECSubWriteReply reply;
  reply.tid = 42;
  reply.committed = true;
  reply.applied = true;
  reply.transaction_bytes = 8192;

  ceph::buffer::list encoded;
  reply.encode(encoded);

  ECSubWriteReply decoded;
  auto reply_p = encoded.cbegin();
  decoded.decode(reply_p);
  EXPECT_EQ(decoded.transaction_bytes, reply.transaction_bytes);
}

TEST(pgtransaction, clone_safe_create_traverse)
{
  hobject_t h, h2;
  h2.snap = 1;
  PGTransaction t;
  ASSERT_TRUE(t.empty());
  t.nop(h2);
  ASSERT_FALSE(t.empty());
  t.clone(h, h2);
  unsigned num = 0;
  t.safe_create_traverse(
    [&](const pair<const hobject_t, PGTransaction::ObjectOperation> &p) {
      using T = PGTransaction::ObjectOperation::Init;
      if (num == 0) {
	ASSERT_EQ(p.first, h);
	ASSERT_TRUE(std::holds_alternative<T::Clone>(p.second.init_type));
	ASSERT_EQ(
	  std::get_if<T::Clone>(&p.second.init_type)->source,
	  h2);
      } else if (num == 1) {
	ASSERT_EQ(p.first, h2);
	ASSERT_TRUE(std::holds_alternative<T::None>(p.second.init_type));
      } else {
	ASSERT_LT(num, 2u);
      }
      ++num;
    });
}

TEST(pgtransaction, clone_safe_create_traverse2)
{
  hobject_t h, h2, h3;
  h.snap = 10;
  h2.snap = 5;
  h3.snap = 3;
  PGTransaction t;
  ASSERT_TRUE(t.empty());
  t.nop(h3);
  ASSERT_FALSE(t.empty());
  t.clone(h, h2);
  t.remove(h2);
  t.clone(h2, h3);
  unsigned num = 0;
  t.safe_create_traverse(
    [&](const pair<const hobject_t, PGTransaction::ObjectOperation> &p) {
      using T = PGTransaction::ObjectOperation::Init;
      if (num == 0) {
	ASSERT_EQ(p.first, h);
	ASSERT_TRUE(std::holds_alternative<T::Clone>(p.second.init_type));
	ASSERT_EQ(
	  std::get_if<T::Clone>(&p.second.init_type)->source,
	  h2);
      } else if (num == 1) {
	ASSERT_EQ(p.first, h2);
	ASSERT_TRUE(std::holds_alternative<T::Clone>(p.second.init_type));
	ASSERT_EQ(
	  std::get_if<T::Clone>(&p.second.init_type)->source,
	  h3);
      } else if (num == 2) {
	ASSERT_EQ(p.first, h3);
	ASSERT_TRUE(std::holds_alternative<T::None>(p.second.init_type));
      } else {
	ASSERT_LT(num, 3u);
      }
      ++num;
    });
}

TEST(pgtransaction, clone_safe_create_traverse3)
{
  hobject_t h, h2, h3;
  h.snap = 10;
  h2.snap = 5;
  h3.snap = 3;
  PGTransaction t;
  t.remove(h);
  t.remove(h2);
  t.clone(h2, h3);
  unsigned num = 0;
  t.safe_create_traverse(
    [&](const pair<const hobject_t, PGTransaction::ObjectOperation> &p) {
      using T = PGTransaction::ObjectOperation::Init;
      if (p.first == h) {
	ASSERT_TRUE(p.second.is_delete());
      } else if (p.first == h2) {
	ASSERT_TRUE(std::holds_alternative<T::Clone>(p.second.init_type));
	ASSERT_EQ(
	  std::get_if<T::Clone>(&p.second.init_type)->source,
	  h3);
      }
      ASSERT_LT(num, 2u);
      ++num;
    });
}

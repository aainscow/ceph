// -*- mode:C++; tab-width:8; c-basic-offset:2; indent-tabs-mode:nil -*-
// vim: ts=8 sw=2 sts=2 expandtab

/**
 * What an op charges to the Objecter's objecter_inflight_op_bytes throttle
 * when its lengths do not fit in an int.
 *
 * Pool 1 is replicated with one PG, 1.0, on osd.0, osd.1 and osd.2.  The
 * Objecter has a session per OSD whose connection records the MOSDOps sent
 * on it, and replies are delivered through ms_fast_dispatch2().  The
 * throttle is read through its perf counter.
 */

#include <limits>

#include <gtest/gtest.h>

#include <boost/asio/io_context.hpp>

#include "common/Cond.h"
#include "common/perf_counters_collection.h"
#include "global/global_context.h"
#include "include/rados.h"
#include "messages/MOSDOp.h"
#include "messages/MOSDOpReply.h"
#include "mon/MonClient.h"
#include "msg/Messenger.h"
#include "osd/OSDMap.h"
#include "osd/osd_types.h"
#include "osdc/Objecter.h"
#include "test/osd/MockConnection.h"
#include "test/osd/OSDMapTestHelpers.h"

class RecordingConnection : public MockConnection {
public:
  using MockConnection::MockConnection;
  std::vector<MessageRef> sent;

protected:
  int send_msg(MessageRef&& m) override {
    sent.push_back(std::move(m));
    return 0;
  }
};

class TestObjecterBudget : public ::testing::Test {
protected:
  static constexpr int num_osds = 3;
  static constexpr int64_t pool_id = 1;
  static constexpr uint64_t GiB = 1ull << 30;
  static constexpr int64_t max_budget = std::numeric_limits<int>::max();
  boost::asio::io_context ioc;
  MonClient monc{g_ceph_context, ioc};
  std::unique_ptr<Messenger> msgr{
    Messenger::create_client_messenger(g_ceph_context, "client")};
  std::unique_ptr<Objecter> objecter;
  std::map<int, ceph::ref_t<RecordingConnection>> cons;

  void SetUp() override
  {
    objecter = std::make_unique<Objecter>(g_ceph_context, msgr.get(), &monc, ioc);
    objecter->init();

    OSDMap map;
    uuid_d fsid;
    fsid.generate_random();
    ceph_assert(map.build_simple(g_ceph_context, 1, fsid, num_osds) == 0);
    for (int i = 0; i < num_osds; i++) {
      map.set_state(i, CEPH_OSD_EXISTS | CEPH_OSD_UP);
    }
    pg_pool_t pool;
    pool.type = pg_pool_t::TYPE_REPLICATED;
    pool.size = 3;
    pool.min_size = 2;
    pool.set_pg_num(1);
    pool.set_pgp_num(1);
    OSDMapTestHelpers::add_pool(map, pool_id, pool);
    OSDMapTestHelpers::set_pg_acting(map, pg_t{0, pool_id}, {0, 1, 2});

    objecter->start(&map);

    for (int osd = 0; osd < num_osds; osd++) {
      auto s = new Objecter::OSDSession(g_ceph_context, osd, ioc.get_executor());
      cons[osd] = ceph::make_ref<RecordingConnection>(osd);
      s->con = cons[osd];
      s->con->set_priv(RefCountedPtr{s});
      objecter->osd_sessions[osd] = s;
    }
  }

  void TearDown() override
  {
    objecter->shutdown();
    objecter.reset();
  }

  void poll()
  {
    ioc.restart();
    ioc.poll();
  }

  int64_t throttled_bytes()
  {
    int64_t val = 0;
    bool found = false;
    g_ceph_context->get_perfcounters_collection()->with_counters(
      [&](const PerfCountersCollectionImpl::CounterMap& counters) {
        auto i = counters.find("throttle-objecter_bytes.val");
        if (i != counters.end()) {
          val = static_cast<int64_t>(i->second.data->u64.load());
          found = true;
        }
      });
    ceph_assert(found);
    return val;
  }

  void submit_read(const std::vector<uint64_t>& lengths, Context *onfinish)
  {
    osdc_opvec ops(lengths.size());
    uint64_t off = 0;
    for (size_t i = 0; i < lengths.size(); i++) {
      ops[i].op.op = CEPH_OSD_OP_READ;
      ops[i].op.extent.offset = off;
      ops[i].op.extent.length = lengths[i];
      off += lengths[i];
    }
    ceph_tid_t tid = 0;
    objecter->op_submit(new Objecter::Op(object_t("obj"),
                                         object_locator_t(pool_id),
                                         std::move(ops), CEPH_OSD_FLAG_READ,
                                         onfinish, nullptr),
                        &tid);
    poll();
  }

  void reply_to_last_op()
  {
    ceph_assert(cons[0]->sent.size() == 1);
    auto op = boost::static_pointer_cast<_mosdop::MOSDOp<osdc_opvec>>(
      cons[0]->sent.back());
    auto r = ceph::make_message<MOSDOpReply>();
    r->set_tid(op->get_tid());
    r->set_op_returns(std::vector<pg_log_op_return_item_t>(op->ops.size()));
    r->set_connection(cons[0]);
    objecter->ms_fast_dispatch2(r);
    poll();
  }

  // A read whose lengths add up to 2 GiB or more charges the throttle
  // max_budget while it is in flight, and gives it all back when it
  // completes.
  void read_charges_max_budget(const std::vector<uint64_t>& lengths)
  {
    C_SaferCond done;
    ASSERT_EQ(0, throttled_bytes());
    submit_read(lengths, &done);
    EXPECT_EQ(max_budget, throttled_bytes());
    reply_to_last_op();
    EXPECT_EQ(0, done.wait_for(0));
    EXPECT_EQ(0, throttled_bytes());
  }
};

// librados and neorados keep the budget balanced.
TEST_F(TestObjecterBudget, Balanced3GiBRead)
{
  objecter->set_balanced_budget();
  read_charges_max_budget({3 * GiB});
}

// The OSD's and the MDS's Objecters take the budget without waiting.
TEST_F(TestObjecterBudget, Unbalanced3GiBRead)
{
  read_charges_max_budget({3 * GiB});
}

TEST_F(TestObjecterBudget, Balanced2GiBRead)
{
  objecter->set_balanced_budget();
  read_charges_max_budget({2 * GiB});
}

TEST_F(TestObjecterBudget, Balanced4GiBRead)
{
  objecter->set_balanced_budget();
  read_charges_max_budget({4 * GiB});
}

TEST_F(TestObjecterBudget, BalancedReadsAddingUpTo3GiB)
{
  objecter->set_balanced_budget();
  read_charges_max_budget({GiB + GiB / 2, GiB + GiB / 2});
}

TEST_F(TestObjecterBudget, BalancedSmallRead)
{
  objecter->set_balanced_budget();
  C_SaferCond done;
  submit_read({4096}, &done);
  EXPECT_EQ(4096, throttled_bytes());
  reply_to_last_op();
  EXPECT_EQ(0, done.wait_for(0));
  EXPECT_EQ(0, throttled_bytes());
}

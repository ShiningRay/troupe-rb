# frozen_string_literal: true

require_relative "test_helper"

# 所有权契约（DESIGN §6.5）：租约 + 单调 epoch + fencing token + 交接
class OwnershipTest < Minitest::Test
  class CounterActor < Troupe::Actor
    initial_props { { "n" => 0 } }

    def bump(v = 1)
      props["n"] += v
      save_props
      props["n"]
    end

    def value
      props["n"]
    end
  end

  def test_acquire_renew_release
    store = Troupe::MemoryPropStore.new(ownership: true)
    now = Troupe::Util.now_ms
    r1 = store.acquire_ownership("ns", "C", "u", owner: "A", lease_ms: 60_000)
    assert_equal 1, r1.epoch
    r2 = store.acquire_ownership("ns", "C", "u", owner: "A", lease_ms: 60_000)
    assert_equal 1, r2.epoch, "同 owner 续持不涨 epoch"
    assert_nil store.acquire_ownership("ns", "C", "u", owner: "B", lease_ms: 60_000), "他人持有效租约时取不到"

    # 租约到期被顶替：新 epoch > 旧
    store.ownership_record("ns", "C", "u")[:lease_until] = now - 1
    r3 = store.acquire_ownership("ns", "C", "u", owner: "B", lease_ms: 60_000)
    assert_equal 2, r3.epoch

    # 旧持有者的续租与释放都被拒绝（expected_epoch 不匹配）
    refute store.renew_ownership("ns", "C", "u", owner: "A", expected_epoch: 1, lease_ms: 60_000)
    store.release_ownership("ns", "C", "u", owner: "A", expected_epoch: 1)
    assert_equal "B", store.ownership_record("ns", "C", "u")[:owner]
  end

  def test_failed_activation_releases_ownership
    actor = Class.new(Troupe::Actor) do
      role_id "retry"

      def on_stage
        raise "boom" if fencing_token == 1
      end

      def epoch
        fencing_token
      end
    end
    store = Troupe::MemoryPropStore.new(ownership: true)
    a = Troupe::Testing.rehearsal(actors: [actor], prop_store: store)
    b = Troupe::Testing.rehearsal(actors: [actor], prop_store: store, ownership_acquire_timeout: "0.5s")
    events = []
    a.events.subscribe { |type, _| events << type }

    assert_raises(Troupe::ActivationError) { a.cast(actor, "x").epoch }
    # 调用方先收到异常，等调度线程完成失效处理再检查租约。
    wait_until { a.stage_manager.cell_count.zero? }
    assert_equal %i[activating invalid], events
    rec = store.ownership_record(a.config.namespace, "retry", "x")
    assert_operator rec[:lease_until], :<=, Troupe::Util.now_ms
    assert_equal 2, b.cast(actor, "x").epoch
  ensure
    a&.shutdown!
    b&.shutdown!
  end

  def test_drain_conflict_releases_ownership
    store = Troupe::MemoryPropStore.new(ownership: true)
    troupe = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store)
    assert_equal 0, troupe.cast(CounterActor, "x").value
    ns = troupe.config.namespace
    # 推进已提交版本，让下场保存触发 CAS 冲突。
    stored = store.read(ns, "Counter", "x")
    store.write(ns, "Counter", "x", stored.props, expected_revision: stored.revision,
                schema_version: stored.schema_version, fencing_token: 1)
    events = []
    troupe.events.subscribe { |type, _| events << type }
    troupe.drain_all(timeout: 5)

    assert_equal [:invalid], events
    assert_operator store.ownership_record(ns, "Counter", "x")[:lease_until], :<=, Troupe::Util.now_ms
    assert_equal stored.revision + 1, store.read(ns, "Counter", "x").revision
  ensure
    troupe&.shutdown!
  end

  def test_takeover_rejects_old_owner_writes_fencing
    store = Troupe::MemoryPropStore.new(ownership: true)
    troupe_a = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store, ownership_acquire_timeout: "0.2s")
    troupe_b = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store, ownership_acquire_timeout: "0.2s")

    a = troupe_a.cast(CounterActor, "shared-1")
    assert_equal 5, a.bump(5)
    assert_equal 1, troupe_a.stage_manager.inspect_cell("Counter", "shared-1")["fencingToken"]

    # 顶替：把租约拨到过期，B 抢到 epoch 2（namespace 用配置值，不依赖目录名）
    ns = troupe_a.config.namespace
    store.ownership_record(ns, "Counter", "shared-1")[:lease_until] = Troupe::Util.now_ms - 1
    b = troupe_b.cast(CounterActor, "shared-1")
    assert_equal 5, b.value # B 触发激活，以完整 Props 重新登台
    assert_equal 2, troupe_b.stage_manager.inspect_cell("Counter", "shared-1")["fencingToken"]

    # 旧实例 A 的后续保存被存储拒绝（fencing）→ A 调用方收到 ConflictError
    e = assert_raises(Troupe::ConflictError) { a.bump(100) }
    assert_match(/fencing token 过期/, e.message)

    # B 不受影响；A 已失效，下次调用等待/重新获取（当前被 B 持有 → B 的数据一致）
    assert_equal 6, b.bump(1)
    assert_equal 6, troupe_b.cast(CounterActor, "shared-1").value

    troupe_a.shutdown!
    troupe_b.shutdown!
  end

  def test_activation_waits_and_times_out_when_lease_held
    store = Troupe::MemoryPropStore.new(ownership: true)
    troupe_a = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store)
    troupe_b = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store,
                                         ownership_acquire_timeout: "0.2s")
    troupe_a.cast(CounterActor, "held").bump(1)

    e = assert_raises(Troupe::OwnershipError) do
      troupe_b.cast(CounterActor, "held").bump(1)
    end
    assert_match(/等待所有权超时/, e.message)

    troupe_a.shutdown!
    troupe_b.shutdown!
  end

  def test_takeover_after_lease_expiry_reactivates_on_b
    store = Troupe::MemoryPropStore.new(ownership: true)
    a = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store)
    b = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store, ownership_acquire_timeout: "1s")
    a.cast(CounterActor, "x").bump(7)

    store.ownership_record(a.config.namespace, "Counter", "x")[:lease_until] = Troupe::Util.now_ms - 1
    assert_equal 7, b.cast(CounterActor, "x").value # B 以完整 Props 重新登台

    a.shutdown!
    b.shutdown!
  end
end

  # 接管健康指标（M3）：续租失败 → leaseRenewFailures；所有权确已转移 → handovers
  def test_lease_renew_failure_and_handover_metrics
    store = Troupe::MemoryPropStore.new(ownership: true)
    troupe_a = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store,
                                         ownership_lease: "0.9s")
    troupe_b = Troupe::Testing.rehearsal(actors: [CounterActor], prop_store: store,
                                         ownership_lease: "0.9s", ownership_acquire_timeout: "5s")
    a_agent = troupe_a.cast(CounterActor, "metrics-1")
    assert_equal 1, a_agent.bump(1)

    # 拨过期 A 的租约 → B 接管（epoch 2）；A 的实例仍在跑
    ns = troupe_a.config.namespace
    store.ownership_record(ns, "Counter", "metrics-1")[:lease_until] = Troupe::Util.now_ms - 1
    assert_equal 1, troupe_b.cast(CounterActor, "metrics-1").bump(1), "B 接管成功"
    assert_equal 2, troupe_b.stage_manager.inspect_cell("Counter", "metrics-1")["fencingToken"]

    # A 的心跳续租失败 → 计数；且所有权确已转移 → handover
    wait_until(10) { troupe_a.metrics.snapshot["leaseRenewFailures"] >= 1 }
    assert_operator troupe_a.metrics.snapshot["handovers"], :>=, 1, "所有权确已转移计 handover"
    role_metrics = troupe_a.metrics.snapshot["Counter"]
    assert_operator role_metrics["leaseRenewFailures"], :>=, 1, "角色级计数同样可观测"

    troupe_a.shutdown!
    troupe_b.shutdown!
  end

"""Flip desk storage (flips.py) and its in-game buy orders merged into Tasks.lua (tasks.addon_tasks)."""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from goldmine_server import flips, ledger, tasks  # noqa: E402

NOW = 1796000000


def flip(**kw):
    return {"market": "us-forever-horde-114", "item_id": 1710, "name": "Greater Healing Potion",
            "plan": {"buy_max": 260, "sell": 360, "stack": 5}, "events": [], **kw}


class FlipTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.conn = ledger.connect(os.path.join(self.dir.name, "game.sqlite"))

    def tearDown(self):
        self.conn.close()
        self.dir.cleanup()

    def test_reads_before_the_first_save(self):
        self.assertEqual(flips.list_flips(self.conn), [])
        self.assertFalse(flips.delete(self.conn, 1))
        self.assertEqual(flips.game_orders(self.conn, "x"), [])

    def test_save_update_list_delete(self):
        f = flips.save(self.conn, flip(paper=True))
        self.assertEqual((f["status"], f["paper"], f["plan"]["sell"], f["game"]), ("active", True, 360, None))
        f["events"] = [{"kind": "buy", "t": NOW, "qty": 20, "price": 210},
                       {"kind": "post", "id": "a1", "t": NOW + 60, "qty": 5, "price": 359, "deposit": 0},
                       {"kind": "sold", "post": "a1", "t": NOW + 600}]
        f["status"] = "done"
        g = flips.save(self.conn, f)
        self.assertEqual((g["id"], g["status"], len(g["events"])), (f["id"], "done", 3))
        self.assertEqual(g["events"][1], {"kind": "post", "t": NOW + 60, "id": "a1", "qty": 5, "price": 359, "deposit": 0})
        flips.save(self.conn, flip())
        self.assertEqual([x["status"] for x in flips.list_flips(self.conn)], ["active", "done"])  # active first
        self.assertEqual(len(flips.list_flips(self.conn, "done")), 1)
        self.assertTrue(flips.delete(self.conn, f["id"]))
        self.assertEqual(len(flips.list_flips(self.conn)), 1)

    def test_rejects_bad_input(self):
        for bad, why in [({"item_id": 0}, "item_id"), ({"market": ""}, "market"), ({"status": "open"}, "status"),
                         ({"events": [{"kind": "buy", "t": NOW, "qty": 0, "price": 5}]}, "qty"),
                         ({"events": [{"kind": "buy", "t": NOW, "qty": 1.5, "price": 5}]}, "qty"),
                         ({"events": [{"kind": "steal", "t": NOW}]}, "kind")]:
            with self.assertRaisesRegex(ValueError, why):
                flips.save(self.conn, flip(**bad))
        with self.assertRaises(LookupError):
            flips.save(self.conn, flip(id=99))
        with self.assertRaises(ValueError):
            flips.list_flips(self.conn, "open")

    def order_flip(self, **kw):
        f = flips.save(self.conn, flip(**kw))
        f["plan"]["order"] = {"task": f"f{f['id']}o1", "qty": 40, "max_unit": 260}
        return flips.save(self.conn, f)

    def result(self, plan, task, qty, paid):
        tasks.import_results(self.conn, {"taskResults": [
            {"id": f"{plan}:{task}", "status": "partial", "qty": qty, "paid": paid, "t": NOW, "c": "Snow-Horde"}]})

    def test_orders_ship_as_their_own_plan(self):
        f = self.order_flip()
        self.order_flip(paper=True)                                 # paper flips stay out of the game
        lua = tasks.addon_tasks(self.conn, NOW)
        self.assertIn('plan = "flipdesk"', lua)
        self.assertIn(f'id = "f{f["id"]}o1", kind = "buy", item = 1710, qty = 40, max_unit = 260', lua)
        self.assertEqual(lua.count('kind = "buy"'), 1)
        # Buys under this plan are the addon's to count; buys under another plan come off the order.
        self.result("flipdesk", f"f{f['id']}o1", 10, 2100)
        self.assertIn("qty = 40", tasks.addon_tasks(self.conn, NOW))
        self.result("old-plan", f"f{f['id']}o1", 15, 3000)
        self.assertIn("qty = 25", tasks.addon_tasks(self.conn, NOW))
        real = next(x for x in flips.list_flips(self.conn) if not x["paper"])
        self.assertEqual(real["game"], {"qty": 25, "paid": 5100, "last": NOW})
        self.result("old-plan2", f"f{f['id']}o1", 30, 6000)         # bought it all: nothing to ship
        self.assertIn("tasks = {},", tasks.addon_tasks(self.conn, NOW))

    def test_orders_join_a_real_plan(self):
        f = self.order_flip()
        self.conn.execute("INSERT INTO plans (id, created, expires, paper, budget_min, published, body) VALUES "
                          "('p1', ?, ?, 0, 10, ?, ?)", (NOW, NOW + 3600, NOW, json.dumps(tasks.normalize({
                              "plan": "p1", "expires": NOW + 3600, "budget_min": 10,
                              "tasks": [{"id": "t1", "kind": "scan", "item": 2589, "est_min": 2}]}, NOW))))
        lua = tasks.addon_tasks(self.conn, NOW)
        self.assertIn('plan = "p1"', lua)
        self.assertIn('id = "t1"', lua)
        self.assertIn(f'id = "f{f["id"]}o1"', lua)
        self.assertIn("budget_min = 11", lua)
        f["status"] = "done"
        flips.save(self.conn, f)
        self.assertNotIn(f'f{f["id"]}o1', tasks.addon_tasks(self.conn, NOW))


if __name__ == "__main__":
    unittest.main()

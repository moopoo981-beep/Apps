import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false }
});
const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json"
};
const reply = (data: unknown, status = 200) => new Response(JSON.stringify(data), { headers, status });
const base = "https://byshop.me/api/";
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
async function catalog(id?: string) {
  const response = await fetch(base + "product" + (id ? "?id=" + encodeURIComponent(id) : ""), {
    signal: AbortSignal.timeout(12000), redirect: "error"
  });
  if (!response.ok) throw Error("อ่านรายการ ByShop ไม่สำเร็จ");
  const body = await response.json();
  const rows = Array.isArray(body) ? body : [body];
  return rows.map(row => {
    if (!row || !/^\d+$/.test(String(row.id)) || typeof row.name !== "string" ||
        !/^\d+(\.\d{1,2})?$/.test(String(row.price)) || !/^\d+$/.test(String(row.stock)))
      throw Error("รูปแบบสินค้า ByShop ไม่ตรงคู่มือ");
    return { id: String(row.id), name: row.name, cost: Number(row.price),
      quantity: String(row.status).trim() === "พร้อมจำหน่าย" ? Number(row.stock) : 0,
      description: String(row.product_info ?? ""), image: String(row.img ?? "") };
  });
}
Deno.serve(async req => {
  if (req.method === "OPTIONS") return new Response(null, {headers});
  if (req.method !== "POST") return reply({},405);
  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer /i,"");
    const {data:{user},error} = await db.auth.getUser(token);
    if (error || !user) return reply({message:"กรุณาเข้าสู่ระบบ"},401);
    const args = await req.json();
    if (args.action === "sync") {
      const profile = await db.from("profiles").select("role,status").eq("id",user.id).single();
      if (profile.data?.role !== "admin" || profile.data.status !== "active") return reply({},403);
      const items = await catalog();
      if (!items.length) throw Error("ByShop ส่งรายการว่าง กรุณาตรวจแล้วลองใหม่");
      const saved = await db.rpc("byshop_sync",{items});
      if (saved.error) throw Error(saved.error.message);
      return reply({count:items.length});
    }
    if (args.action !== "buy" || !uuid.test(args.pid) || !uuid.test(args.requestKey) ||
        !Number.isFinite(args.quote) || args.quote<=0) return reply({message:"ข้อมูลไม่ครบ"},400);
    const existing = await db.from("orders").select("id,status,product_id").eq("user_id",user.id)
      .eq("request_id",args.requestKey).maybeSingle();
    if (existing.error) throw Error("อ่านประวัติไม่สำเร็จ");
    if (existing.data) {
      if (existing.data.product_id !== args.pid) throw Error("รหัสคำขอซ้ำ");
      return reply({status:existing.data.status,id:existing.data.id});
    }
    const key = Deno.env.get("BYSHOP_API_KEY");
    if (!key) throw Error("แอดมินยังไม่ได้ตั้งค่า BYSHOP_API_KEY");
    const product = await db.from("products").select("api_product_id").eq("id",args.pid)
      .eq("product_type","byshop").eq("is_active",true).single();
    if (!product.data) throw Error("สินค้าไม่เปิดขาย");
    const id = product.data.api_product_id;
    const live = (await catalog(id)).find(row => row.id===id);
    if (!live?.quantity) throw Error("ByShop ไม่มีสินค้าพร้อมขาย");
    const claim = await db.rpc("byshop_claim",{buyer:user.id,pid:args.pid,request_key:args.requestKey,
      quote:args.quote,live_cost:live.cost});
    if (claim.error) throw Error(claim.error.message);
    const order = claim.data;
    if (!order.send) return reply({id:order.id,status:order.status});
    // A timeout can occur after the vendor has charged the wallet. Never repeat this POST.
    try {
      const res = await fetch(base+"buy",{method:"POST",redirect:"error",signal:AbortSignal.timeout(18000),
        body:new URLSearchParams({keyapi:key,id,username_customer:order.id})});
      if (!res.ok) throw Error();
      const data = await res.json();
      const ok = data.status==="success" && Boolean(data.orderid) && typeof data.info==="string";
      if (!ok && data.status!=="error") throw Error();
      const finish = await db.rpc("byshop_finish",{oid:order.id,ok,reference:ok?String(data.orderid):null,
        details:ok?data.info:null});
      if (finish.error) throw Error();
      return reply({id:order.id,status:ok?"success":"refunded"});
    } catch {
      return reply({id:order.id,status:"byshop_pending"});
    }
  } catch (err) {
    return reply({message:err instanceof Error ? err.message : "ดำเนินการไม่สำเร็จ"});
  }
});

# ติดตั้ง ByShop ในร้านที่ใช้ setup.sql อยู่แล้ว
1. คัดลอกไฟล์จาก ZIP ทับใน Apps-publish โดยคง config.js ของร้านไว้
2. ใน Supabase SQL Editor รัน supabase/byshop.sql หนึ่งครั้ง เท่านั้นหลัง setup.sql
3. ตั้งค่า BYSHOP_API_KEY ใน Supabase Dashboard → Edge Functions → Secrets ใช้ keyapi ของบัญชีตัวแทน
4. เปิด CMD ใน Apps-publish ใช้ Node.js รุ่นที่รองรับ Supabase CLI แล้วรัน (แทน PROJECT_REF ด้วยรหัสโปรเจกต์)
```cmd
npx supabase login
npx supabase functions deploy byshop --project-ref PROJECT_REF --no-verify-jwt
git add index.html supabase/byshop.sql supabase/functions/byshop/index.ts BYSHOP.md
git commit -m "Add ByShop catalog, item margins and automatic checkout"
git push origin HEAD:main
```
ฟังก์ชันตรวจ access token กับ Supabase Auth ด้วย getUser ทุกคำขอ และตรวจสิทธิ์แอดมินก่อนซิงก์
5. ไปหน้าแอดมิน → สินค้า → ซิงก์สินค้า ByShop → ตั้งกำไรต่อชิ้น → เปิดขาย ราคาขายเท่ากับต้นทุนบวกกำไร สินค้าใหม่ปิดขายจนกว่าแอดมินจะเปิด สินค้าต้นทุนศูนย์ต้องตั้งกำไรให้ราคาขายมากกว่าศูนย์ เว็บตรวจราคาซ้ำก่อนส่งคำสั่งซื้อ ราคาฝั่ง ByShop อาจเปลี่ยนระหว่างการตรวจและการซื้อ
6. ทดลองด้วยสินค้า TEST API รหัส 100 ก่อนเปิดสินค้าจริง ตรวจราคาต้นทุน 0.00 ที่ ByShop ณ เวลาทดสอบ ตั้งกำไรสำหรับการทดสอบและใช้บัญชีลูกค้าทดสอบที่มีเครดิตเพียงพอ เปรียบเทียบออเดอร์ ยอดเครดิต และประวัติ ByShop
7. ถ้าสถานะ byshop_pending ให้ตรวจประวัติในบัญชี ByShop ด้วย username_customer ซึ่งเท่ากับ UUID ของออเดอร์ร้าน เว็บจะไม่ส่งคำสั่งซื้อเดิมซ้ำ หลังยืนยันกับผู้ให้บริการแล้ว เจ้าของร้านใช้ SQL Editor เพื่อปิดรายการตามผลจริง เลือกคำสั่งเดียว:
```sql
-- ByShop ยืนยันส่งมอบแล้ว
select public.byshop_finish('UUID-ออเดอร์ร้าน',true,'เลขออเดอร์ ByShop','ข้อมูลส่งมอบของลูกค้า');
-- หรือ ByShop ยืนยันว่าไม่ได้รับออเดอร์และไม่หักเงิน
select public.byshop_finish('UUID-ออเดอร์ร้าน',false,null,null);
```
การขายจริงหักเงินจากกระเป๋า ByShop ตามต้นทุน สลิปใช้ขั้นตอนแอดมินอนุมัติในระบบเดิม

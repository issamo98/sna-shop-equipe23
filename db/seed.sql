-- Phase 1: Initial Product Catalog Seed
-- Re-runnable without creating duplicate rows. No users are seeded here.
-- If a product (same UNIQUE name) already exists, "id = id" changes nothing.
-- Why: re-running setup must NOT reset stock, otherwise stock would no longer
-- match the orders already placed.

USE shop;

INSERT INTO products (name, price, stock) VALUES
  ('Wireless Ergonomic Mouse', 39.99, 35),
  ('Mechanical Keyboard TKL', 89.50, 20),
  ('USB-C Multiport Hub', 45.00, 40),
  ('27-Inch 4K IPS Monitor', 329.99, 12),
  ('Noise-Cancelling Headphones', 149.00, 18),
  ('1080p Autofocus Webcam', 59.95, 25),
  ('Aluminum Laptop Stand', 34.50, 45),
  ('Extended Microfiber Desk Mat', 24.99, 50)
ON DUPLICATE KEY UPDATE id = id;

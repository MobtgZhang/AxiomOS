with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Memory.Buddy with Preelaborate is
   Max_Order : constant := 10;       --  block of 2**10 pages
   Max_Pages : constant := 1024;     --  region capacity, equals 2**Max_Order
   Max_CPUs : constant := 4;
   Hot_Depth : constant := 8;        --  per-CPU stack depth
   Burst : constant := 4;            --  refill / drain batch size

   type Plane is (Unmovable, Movable);
   type CPU_Index is range 0 .. Max_CPUs - 1;

   type Bitmap is array (Natural range 0 .. Max_Pages - 1) of Boolean;
   type Plane_Bitmap is array (Plane) of Bitmap;
   type Order_Bitmap is array (Natural range 0 .. Max_Order) of Plane_Bitmap;
   type Block_Planes is array (Natural range 0 .. Max_Pages - 1) of Plane;
   type Plane_Table is array (Natural range 0 .. Max_Order) of Block_Planes;
   type Hot_Page is record
      Page : Natural := 0;
      Valid : Boolean := False;
   end record;
   type Hot_Stack is array (Natural range 0 .. Hot_Depth - 1) of Hot_Page;
   type Page_Cache is limited record
      Stack : Hot_Stack;
      Refills, Drains : U64 := 0;
   end record;
   type Cache_Array is array (CPU_Index) of Page_Cache;

   type Allocator is limited record
      Region : U64 := 0;            --  physical address of page 0
      Pages : Natural := 0;         --  power of two, at most Max_Pages
      Free : Order_Bitmap;          --  free block per order and plane
      Plane_At : Plane_Table;       --  plane of the block at each order
      Caches : Cache_Array;
      Allocated : Natural := 0;     --  pages handed out
   end record;

   --  Pages must be a power of two within Max_Pages; the region must be
   --  page aligned. Everything starts as one Movable block.
   procedure Initialize (Item : in out Allocator; Region : U64;
                         Pages : Natural; Result : out Status);
   --  Allocate 2**Order pages from the requested plane, falling back to the
   --  other plane when the request cannot be satisfied. Returns the block
   --  base address.
   procedure Allocate (Item : in out Allocator; Order : Natural;
                       Kind : Plane; Address : out U64; Result : out Status);
   --  Return a block obtained from Allocate. Order must be the exact power
   --  of two handed out and the base must match.
   procedure Release (Item : in out Allocator; Address : U64;
                      Order : Natural; Result : out Status);
   --  Order-0 fast path through the per-CPU cache; bursts refill and drain
   --  so the shared free planes are touched in batches.
   procedure Alloc_Page (Item : in out Allocator; CPU : CPU_Index;
                         Kind : Plane; Address : out U64;
                         Result : out Status);
   procedure Free_Page (Item : in out Allocator; CPU : CPU_Index;
                        Address : U64; Result : out Status);
   function Free_Pages (Item : Allocator) return Natural is
     (Item.Pages - Item.Allocated);
private
   function Block_Of (Item : Allocator; Address : U64;
                      Order : Natural) return Natural;
end AxiomOS.Memory.Buddy;

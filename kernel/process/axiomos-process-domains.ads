--  M5 of ADR-0002: bounded resource domains.
--
--  The Hurd critique's central lesson: a system without kernel side
--  resource accounting cannot bound a runaway or malicious process, and
--  pushing the accounting into a user-space server turns scheduling into a
--  cross-server round trip. Domains are therefore kernel objects: a fixed
--  table of accounts, each bounding pages, handles and threads with a CPU
--  weight share. Jobs charge a page estimate at admission and refund on
--  completion, cancellation or failure; the kernel charges live handles
--  and threads as process state grows.
--  Zero limits mean unlimited; the weight is in basis points of one CPU.
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Process.Domains with Preelaborate is
   Max_Domains : constant := 8;

   type Domain_Id is new U64;
   No_Domain : constant Domain_Id := 0;

   type Counter is (Pages, Handles, Threads);
   type Domain_State is (Empty, Active);
   type Limits is record
      Pages : U64 := 0;      --  0 means unlimited
      Handles : U64 := 0;
      Threads : U64 := 0;
      Weight : U32 := 100;   --  basis points of one CPU
   end record;
   type Usage is record
      Pages, Handles, Threads : U64 := 0;
   end record;
   type Domain_Record is record
      State : Domain_State := Empty;
      Generation : U32 := 1;
      Bound : Limits;
      Held : Usage;
   end record;
   type Domain_Array is array (Positive range 1 .. Max_Domains)
     of Domain_Record;
   type Table is limited record
      Entries : Domain_Array;
   end record;

   procedure Initialize (Item : in out Table);
   procedure Create (Item : in out Table; Bound : Limits;
                     Id : out Domain_Id; Result : out Status);
   --  Removing a domain that still holds resources is refused: refunds
   --  from other paths must keep landing somewhere.
   procedure Destroy (Item : in out Table; Id : Domain_Id;
                      Result : out Status);
   procedure Set_Limit (Item : in out Table; Id : Domain_Id;
                        Bound : Limits; Result : out Status);
   --  Charge an amount against the domain. Out_Of_Memory when the limit
   --  would be exceeded; nothing is charged in that case.
   procedure Charge (Item : in out Table; Id : Domain_Id;
                     Kind : Counter; Amount : U64; Result : out Status);
   procedure Refund (Item : in out Table; Id : Domain_Id;
                     Kind : Counter; Amount : U64; Result : out Status);
   function Holding (Item : Table; Id : Domain_Id;
                     Kind : Counter) return U64;
   --  True when charging Amount would not exceed the bound (zero bounds
  --  are unlimited). A pure query, so admission loops can filter first.
   function Fits (Item : Table; Id : Domain_Id; Kind : Counter;
                  Amount : U64) return Boolean;
   function Count (Item : Table) return Natural;
   function Resolve (Item : Table; Id : Domain_Id) return Natural;
end AxiomOS.Process.Domains;

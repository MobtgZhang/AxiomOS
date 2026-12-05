--  M2 of ADR-0002: bounded virtual memory areas.
--
--  A VMA is the process view of a mapping: a virtual range with rights, a
--  backing kind (anonymous or file), and for file mappings the backing node
--  and file offset. The table is kept ordered by base address so lookups and
--  neighbour queries are simple scans. Partial protection changes split the
--  affected VMA into at most three pieces. Page-fault classification maps a
--  faulting access to a status the trap path can translate directly.
--  Reverse mapping (physical page to VMA) arrives with the page cache; this
--  package records the file identity needed for it.
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.Virtual;
package AxiomOS.Memory.VMA with Preelaborate is
   Max_Areas : constant := 32;
   Page_Size : constant U64 := 4096;

   type Kind is (Anonymous, File);
   type Area is record
      Base, Length : U64 := 0;
      Readable : Boolean := True;
      Writable, Executable : Boolean := False;
      Backing : Kind := Anonymous;
      Node : U64 := 0;
      Offset : U64 := 0;
      Copy_On_Write : Boolean := False;
      Used : Boolean := False;
   end record;
   type Area_Array is array (Positive range 1 .. Max_Areas) of Area;
   type Table is limited record
      Entries : Area_Array;
   end record;

   procedure Initialize (Item : in out Table);
   --  Insert a mapping; ranges must be page aligned, non-empty, disjoint
   --  from existing areas and ordered anywhere in the table.
   procedure Map (Item : in out Table; Base, Length : U64;
                  Rights : Memory.Virtual.Permissions; Backing : Kind;
                  Node, Offset : U64; Result : out Status);
   procedure Unmap (Item : in out Table; Base, Length : U64;
                    Result : out Status);
   --  Change rights on a possibly partial range, splitting areas as needed.
   procedure Protect (Item : in out Table; Base, Length : U64;
                      Rights : Memory.Virtual.Permissions;
                      Result : out Status);
   --  Index of the area covering the address, or 0.
   function Find (Item : Table; Address : U64) return Natural;
   --  Classify a faulting access against the covering area.
   --  Not_Found: no area; Permission_Denied: rights mismatch;
   --  Copy_On_Write: write to a COW area (caller performs the copy);
   --  Success: access is allowed.
   function Fault (Item : Table; Address : U64; Write, Execute : Boolean)
                   return Status;
   function Areas (Item : Table) return Natural;
private
   --  True when every address in [Base, Base+Length) lies inside some
   --  area, so Protect and Unmap never fabricate or detach mappings.
   function Fully_Mapped (Item : Table; Base, Length : U64) return Boolean;
   --  Internal: remove every area overlapping [Base, Base+Length) after
   --  recording the removed parts, then insert the remainder pieces.
   procedure Split_Away (Item : in out Table; Base, Length : U64;
                         Result : out Status);
end AxiomOS.Memory.VMA;

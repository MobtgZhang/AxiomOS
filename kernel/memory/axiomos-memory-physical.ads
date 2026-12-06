with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Memory.Physical with Preelaborate is
   Max_Pages : constant := 1_048_576;
   Max_Regions : constant := 128;
   Inline_Pages : constant := 4096;
   type Owner is (Free, Kernel, Page_Table, Process, DMA, Firmware, User_Metadata);
   type Page_Metadata is record
      Kind : Owner := Free;
      References : U16 := 0;
   end record;
   subtype Run_Index is Natural range 0 .. Max_Pages;
   No_Run : constant Run_Index := Max_Pages;
   subtype Run_Order is Natural range 0 .. 20;
   type Run_Heads is array (Run_Order) of Run_Index;
   type Free_Run is record
      Length : Natural;
      Previous, Next : Run_Index;
   end record;
   type Page_Record is record
      Metadata : Page_Metadata;
      Run : Free_Run;
   end record;
   type Page_Array is array (Natural range 0 .. Inline_Pages - 1) of aliased Page_Record;
   type Region is record
      Base : U64 := 0;
      End_Address, Metadata_Base : U64 := 0;
      Pages, Offset : Natural := 0;
      Heads : Run_Heads := [others => No_Run];
   end record;
   type Region_Array is array (Positive range 1 .. Max_Regions) of Region;
   type Allocator is limited record
      Regions : Region_Array;
      Region_Count, Total, Available, Inline_Used : Natural := 0;
      Emergency_Reserve : Natural := 0;
      Entries : Page_Array;
   end record;
   procedure Reset (State : in out Allocator);
   procedure Add_Region (State : in out Allocator; Base, Length : U64;
                         Result : out Status; In_Place : Boolean := False);
   procedure Allocate (State : in out Allocator; Count : Positive;
                       Alignment : U64; Kind : Owner;
                       Address : out U64; Result : out Status);
   -- Exclusive upper bound for DMA and low-memory startup constraints.
   procedure Allocate_Below (State : in out Allocator; Count : Positive;
                             Alignment, Limit : U64; Kind : Owner;
                             Address : out U64; Result : out Status);
   procedure Release (State : in out Allocator; Address : U64;
                      Count : Positive; Result : out Status);
   procedure Retain (State : in out Allocator; Address : U64;
                     Result : out Status);
   function Contains (State : Allocator; Address : U64) return Boolean;
   function Free_Pages (State : Allocator) return Natural is (State.Available);
end AxiomOS.Memory.Physical;

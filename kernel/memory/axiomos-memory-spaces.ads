with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.Physical;
with AxiomOS.Memory.Virtual;
package AxiomOS.Memory.Spaces is
   use type U64;
   -- The dynamic user arena is outside the kernel's physical identity window
   -- and is representable by every supported MMU.
   User_First : constant U64 := 16#10_0000_0000#;
   User_End : constant U64 := User_First + 256 * 1024 * 1024;
   Max_Allocation : constant U64 := Virtual.Frame_List_Capacity;
   Max_Committed : constant U64 := 16 * 1024 * 1024;
   procedure Allocate (Pages : in out Physical.Allocator;
                       Space : in out Virtual.Address_Space; Root : U64;
                       Address, Length : U64; Rights : Virtual.Permissions;
                       Result : out Status; Deferred : Boolean := False);
   procedure Populate (Pages : in out Physical.Allocator;
                       Space : Virtual.Address_Space; Root, Address, Length : U64;
                       Write : Boolean; Result : out Status);
   procedure Populate_With_Reclaim (Pages : in out Physical.Allocator;
                                    Space : Virtual.Address_Space; Root, Address, Length : U64;
                                    Write : Boolean; Result : out Status);
   procedure Release (Pages : in out Physical.Allocator;
                      Space : in out Virtual.Address_Space; Root : U64;
                      Address, Length : U64; Result : out Status);
   procedure Allocate_Stack (Pages : in out Physical.Allocator;
                             Space : in out Virtual.Address_Space; Root, Base, Length : U64;
                             Result : out Status);
   procedure Release_Stack (Pages : in out Physical.Allocator;
                            Space : in out Virtual.Address_Space; Root, Base, Length : U64;
                            Result : out Status);
   procedure Protect (Pages : in out Physical.Allocator;
                      Space : in out Virtual.Address_Space; Root : U64;
                      Address, Length : U64; Rights : Virtual.Permissions;
                      Result : out Status);
   procedure Release_Backing (Pages : in out Physical.Allocator;
                              Item : Virtual.Mapping; Result : out Status);
end AxiomOS.Memory.Spaces;

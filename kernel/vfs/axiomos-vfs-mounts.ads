with AxiomOS.Storage.Ext;
package AxiomOS.VFS.Mounts with Preelaborate is
   procedure Mount_Root (FS : in out File_System; Disk : Storage.Device; Result : out Status;
                         Allow_Data_Write : Boolean := False);
   -- Absolute canonical paths, longest component prefix. The caller serializes
   -- mount, lookup and handle operations on a filesystem instance.
   function Resolve (FS : File_System; Canonical : String) return Mount_Id;
   procedure Mount_Disk (FS : in out File_System; Path : String;
                         Disk : Storage.Device; Result : out Status; Allow_Data_Write : Boolean := False);
   procedure Mount_Tmpfs (FS : in out File_System; Path : String; Result : out Status);
   procedure Unmount (FS : in out File_System; Path : String; Result : out Status);
   procedure Lookup (FS : in out File_System; Path : String; Id : out Node_Id; Result : out Status;
                     Backend : Storage.Read_Operation := null; Reader : Storage.Read_Operation := null);
   function Uses_Device (FS : File_System; Id : Node_Id; Reader : Storage.Read_Operation) return Boolean;
   procedure Plan_EXT_Read (FS : File_System; Id : Node_Id; Offset : U64; Length : Natural;
                            Backend, Reader : Storage.Read_Operation; Plan : out Storage.Ext.Transfer_Plan;
                            Result : out Status);
   procedure Read (FS : File_System; Id : Node_Id; Offset : U64;
                   Buffer : out Bytes; Count : out Natural; Result : out Status;
                   Transport : Storage.Device := (others => <>));
   procedure Write (FS : in out File_System; Id : Node_Id; Offset : U64;
                    Buffer : Bytes; Count : out Natural; Result : out Status;
                    Transport : Storage.Device := (others => <>));
   type File_Edit is (Create, Grow, Remove);
   procedure Edit_File (FS : in out File_System; Path : String; Action : File_Edit;
                        New_Length : U64; Result : out Status;
                        Backend : Storage.Device := (others => <>);
                        Transport : Storage.Device := (others => <>));
   procedure Create_File (FS : in out File_System; Path : String; Result : out Status);
   procedure Grow_File (FS : in out File_System; Path : String; Length : U64; Result : out Status);
   procedure Remove_File (FS : in out File_System; Path : String; Result : out Status);
end AxiomOS.VFS.Mounts;
